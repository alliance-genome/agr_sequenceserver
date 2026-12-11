require 'digest'
require 'json'
# URI.encode_www_form, for forwarding a query string into a redirect. Loaded
# transitively by sinatra today, named here because a Location header should
# not depend on that staying true.
require 'uri'
require 'tilt/erb'
require 'sinatra/base'

require 'sequenceserver/job'
require 'sequenceserver/blast'
require 'sequenceserver/blast/tasks'
require 'sequenceserver/report'
require 'sequenceserver/database'
require 'sequenceserver/sequence'
require 'sequenceserver/makeblastdb'
require 'rack/csrf'

module SequenceServer
  # Controller.
  class Routes < Sinatra::Base
    # See
    # http://www.sinatrarb.com/configuration.html
    configure do
      # We don't need Rack::MethodOverride. Let's avoid the overhead.
      disable :method_override

      # Ensure exceptions never leak out of the app. Exceptions raised within
      # the app must be handled by the app.
      disable :show_exceptions, :raise_errors

      # Make it a policy to dump to 'rack.errors' any exception raised by the
      # app.
      enable :dump_errors

      # We don't want Sinatra do setup any loggers for us. We will use our own.
      set :logging, nil

      # Override in config.ru if the instance is served under a subpath
      # e.g. for example.org/our-sequenceserver set to '/our-sequenceserver'
      set :root_path_prefix, ''

      # Do not reach for `set :absolute_redirects, false` here. It is a no-op
      # under WEBrick, which rewrites a relative Location into an absolute one
      # itself: httpresponse.rb:317-322 does
      # `@header['location'] = @request_uri.merge(location).to_s`, and
      # @request_uri carries the scheme the container saw. Tried on
      # 2026-12-11; the Location came back absolute and http regardless. The
      # scheme has to be chosen explicitly instead, which external_scheme
      # does.

      set :layout, :'layout'
    end

    # See
    # http://www.sinatrarb.com/intro.html#Mime%20Types
    configure do
      mime_type :fasta, 'text/fasta'
      mime_type :xml,   'text/xml'
      mime_type :tsv,   'text/tsv'
    end

    configure do
      # Public, and views directory will be found here.
      set :root, File.join(__dir__, '..', '..')

      # Allow :frame_options to be configured for Rack::Protection.
      #
      # By default _any website_ can embed SequenceServer in an iframe. To
      # change this, set `:frame_options` config to :deny, :sameorigin, or
      # 'ALLOW-FROM uri'.
      set :protection, lambda {
        frame_options = SequenceServer.config[:frame_options]
        frame_options && { frame_options: frame_options }
      }

      use(
        Rack::Session::Cookie,
        key: 'rack.session.sequenceserver',
        secret: ENV.fetch('SESSION_SECRET') { SecureRandom.alphanumeric(64) }
      )

      use Rack::Csrf, raise: true unless ENV['SKIP_CSRF_PROTECTION'] == 'true'
    end

    unless ENV['SEQUENCE_SERVER_COMPRESS_RESPONSES'] == 'false'
      # Serve compressed responses.
      use Rack::Deflater
    end

    # For any request that hits the app,  log incoming params at debug level.
    before do
      logger.debug params
    end

    # Set JSON content type for JSON endpoints.
    before '*.json' do
      content_type 'application/json'
    end

    # Returns base HTML. Rest happens client-side: rendering the search form.
    get '/blast/' do
      erb :search, layout: settings.layout
    end

    # Directory names that must never be the target of a bare /blast/:mod/ link:
    # they hold in-progress or test data that curators should not be sent to.
    NON_PUBLIC_VERSION_DIR = /\A(dev|test|staging)\z|test\z/i

    # Redirect /blast/:mod/ to the newest published version for that MOD, so that
    # /blast/WB/ is a stable bookmark that survives a data release.
    get '/blast/:mod/' do
      mod = params[:mod]
      # Reject anything that is not a bare MOD name before it reaches the
      # filesystem or the Location header (traversal, CRLF, scheme injection).
      halt 404, 'No databases found' unless mod =~ /\A[A-Za-z0-9_-]+\z/

      # From the config, like database_dir_for. The literal "/db" was here and
      # in the alias route below, the last two of five places that hardcoded a
      # path the container happens to use. Same value in every deployment,
      # since all three set `:database_dir: "/db"`.
      db_base = File.join(SequenceServer.config[:database_dir], mod)
      halt 404, 'No databases found' unless File.directory?(db_base)

      versions = Dir.children(db_base).reject do |e|
        e.start_with?('.') ||
          !File.directory?(File.join(db_base, e)) ||
          e.match?(NON_PUBLIC_VERSION_DIR)
      end
      halt 404, 'No databases found' if versions.empty?

      # Sort on the numeric components so WS298 beats WS99, then on the name so
      # that ties (e.g. two datasets sharing a release number) resolve the same
      # way on every host rather than following directory order.
      latest = versions.max_by { |v| [v.scan(/\d+/).map(&:to_i), v] }

      redirect "#{external_scheme}://#{request.host_with_port}" \
              "/blast/#{mod}/#{latest}/#{forwarded_query}", 302
    end

    # Returns features/roadmap page
    get '/blast/features' do
      erb :features, layout: :layout_simple
    end

    get '/blast/sitemap.xml' do
        send_file("/db/sitemap.xml",
                type: 'application/xml',
                filename: 'sitemap.xml')
    end

    get '/blast/environment_info.json' do
      # settings.root, not the literal "/sequenceserver". That string is only
      # the app's path inside the container image, and this was the third place
      # carrying it: the other two were the environment.json readers fixed in
      # #43. Anywhere else the route answered 404 for a file that was present.
      file_path = File.join(settings.root, 'public', 'environments',
                            'environment_info.json')
      halt 404, 'File not found' unless File.exist?(file_path)

      send_file(file_path, type: 'application/json',
                           filename: 'environment_info.json')
    end

    # Candidates for a gene symbol, for the search form's gene box.
    #
    # Deliberately a list rather than a sequence. ?name= resolves a symbol to ONE
    # record by taking the first database that matches, which is fine for a deep
    # link but wrong for a box someone types into: 16 of SGD's fungal databases
    # carry an "act1", so a curator typing ACT1 there was silently handed
    # Candida albicans. Each candidate names the organism it came from, and the
    # user chooses.
    #
    # Searches both sequence types. WormBase carries symbols only on its protein
    # databases -- its nucleotide sets are genome assemblies with no locus= -- so
    # filtering by type would make the box useless there.
    get '/blast/:segment1/:segment2/gene_search' do
      content_type :json

      query = params[:q].to_s.strip
      # Only the empty query is rejected. A two-character floor would have been
      # the obvious guard against scanning on every keystroke, but FlyBase has
      # 17 single-character gene symbols -- w, y, a, d, e, f and the rest -- so
      # it would make them unsearchable on the MOD that asked for this box.
      # Debouncing belongs in the UI, not in a rule about gene names.
      return [].to_json if query.empty?
      halt 400, { error: 'Invalid gene name' }.to_json unless query =~ /\A[a-zA-Z0-9_\-.]+\z/

      env_database_dir = database_dir_for(params[:segment1], params[:segment2])
      makeblastdb(env_database_dir).scan
      Database.collection = makeblastdb(env_database_dir).formatted_fastas

      gene_search_candidates(query, organism_by_title(params[:segment1], params[:segment2])).to_json
    end

    # Returns data that is used to render the search form client side. These
    # include available databases and user-defined search options.
    get '/blast/:segment1/:segment2/searchdata.json' do
      env_database_dir = database_dir_for(params[:segment1], params[:segment2])
      makeblastdb(env_database_dir).scan

      fail NO_BLAST_DATABASE_FOUND, env_database_dir if !makeblastdb(env_database_dir).any_formatted?
      Database.collection = makeblastdb(env_database_dir).formatted_fastas

      query_sequence = Database.retrieve(params[:query])

      # Support ?name=YFL039C&type=dna to look up a gene by locus tag.
      #
      # The preferred deployment is consulted first, then this one. Order
      # matters: SGD's fungal set holds its own cerevisiae coding database, so
      # a local-first lookup answered ?name=ACT1 with the RefSeq record
      # NC_001138.5_cds_NP_116614.1 and never reached SGD's own. SGD asked for
      # their record on 2026-12-08.
      if !query_sequence && params[:name]
        type = params[:type] || 'dna'
        query_sequence = lookup_sequence_in_preferred(params[:segment1], params[:segment2],
                                                     params[:name], type)
        query_sequence ||= lookup_sequence_by_name(params[:name], type, env_database_dir)
      end

      searchdata = {
        query: query_sequence,
        database: Database.all,
        #options: Database.config[:options] deleted when pulled upstream
        options: SequenceServer.config[:options],
        blastTaskMap: SequenceServer::BLAST::Tasks.to_h
      }

      searchdata.update(tree: Database.tree) if SequenceServer.config[:databases_widget] == 'tree'

      # Load database ordering config if it exists
      database_order_path = File.join(settings.root, 'public', 'configs', 'database_order.json')
      if File.exist?(database_order_path)
        searchdata[:databaseOrder] = JSON.parse(File.read(database_order_path))
      end

      # If a job_id is specified, update searchdata from job meta data (i.e.,
      # query, pre-selected databases, advanced options used). Query is only
      # updated if params[:query] is not specified.
      update_searchdata_from_job(searchdata) if params[:job_id]

      searchdata.to_json
    end

    post '/blast/:segment1/:segment2' do
        handle_blast_request(params)
    end

    post '/blast/:segment1/:segment2/' do
        handle_blast_request(params)
    end

    # Queues a search job and redirects to `/:jid`.
    def handle_blast_request(params)
      if params[:input_sequence]
        @input_sequence = params[:input_sequence]
        erb :search, layout: settings.layout
      else
        # Map blast_params from frontend to advanced parameter expected by backend
        if params[:blast_params] && !params[:advanced]
          params[:advanced] = params[:blast_params]
        end

        # Load THIS request's databases before validating the submitted ids
        # against them. Every other route that touches Database does this; the
        # search POST did not, so it validated against whatever collection an
        # earlier, unrelated request had left behind. It worked whenever the
        # previous request happened to be for the same MOD, and failed with
        # "Database id should be one of ...", HTTP 400, when it was not --
        # which is to say it failed when two MODs were searched at once.
        env_database_dir = database_dir_for(params[:segment1], params[:segment2])
        makeblastdb(env_database_dir).scan
        Database.collection = makeblastdb(env_database_dir).formatted_fastas

        job = Job.create(params)
        redirect_url = "#{external_scheme}://#{request.host_with_port}" \
                       "/blast/#{params[:segment1]}/#{params[:segment2]}/#{job.id}"
        redirect to(redirect_url)
      end
    end

    # Returns results for the given job id in JSON format.  Returns 202 with
    # an empty body if the job hasn't finished yet.
    get '/blast/:segment1/:segment2/:jid.json' do
      jid = params[:jid]
      job = Job.fetch(jid)
      halt 404, { error: 'Job not found' }.to_json if job.nil?
      halt 202 unless job.done?

      # settings.root, not the literal "/sequenceserver", which is only the app's
      # path inside the container image. Outside it the file was never found, the
      # branch below fell back to an empty config, and every hit lost its genome
      # browser and MOD gene links -- silently, since an empty config is also
      # what a release with no environment.json legitimately has.
      env_file_path = environment_file_path(params[:segment1], params[:segment2])

      # Load environment config if it exists, otherwise use empty config
      env_config = if File.exist?(env_file_path)
        JSON.parse(File.read(env_file_path))
      else
        puts "WARNING: Environment config not found at #{env_file_path}"
        { "data" => [] }
      end

      report = BLAST::Report.new(job, env_config["data"])

      halt 202 unless report.done?

      if display_large_result_warning?(report.xml_file_size)
        halt 200, large_result_warning_payload(jid).to_json
      end

      report.to_json
    end

    # Returns base HTML. Rest happens client-side: polling for and rendering
    # the results.
    get '/blast/:segment1/:segment2/:jid' do |segment1, segment2, jid|
      job = Job.fetch(jid)
      halt 404, File.read(File.join(settings.root, 'public/404.html')) if job.nil?

      erb :report, layout: settings.layout
    end

    # @params sequence_ids: whitespace separated list of sequence ids to
    # retrieve
    # @params database_ids: whitespace separated list of database ids to
    # retrieve the sequence from.
    # @params download: whether to return raw response or initiate file
    # download
    #
    # Use whitespace to separate entries in sequence_ids (all other chars exist
    # in identifiers) and retreival_databases (we don't allow whitespace in a
    # database's name, so it's safe).
    get '/blast/:segment1/:segment2/get_sequence/' do
      content_type :json

      # Initialize database collection for this request
      env_database_dir = database_dir_for(params[:segment1], params[:segment2])
      makeblastdb(env_database_dir).scan
      Database.collection = makeblastdb(env_database_dir).formatted_fastas

      sequence_ids = params[:sequence_ids].to_s.split(',').uniq
      database_ids = params[:database_ids].to_s.split(',')
      if sequence_ids.empty?
        status 422
        return { error: 'No sequence ids provided' }.to_json
      end

      if database_ids.empty?
        status 422
        return { error: 'No database ids provided' }.to_json
      end
      begin
        sequences = Sequence::Retriever.new(sequence_ids, database_ids)
        sequences.to_json
      rescue => e
        status 500
        { error: e.message, error_msgs: [[e.class.to_s, e.message]], sequences: [] }.to_json
      end
    end

    post '/blast/:segment1/:segment2/get_sequence' do
      # Initialize database collection for this request
      env_database_dir = database_dir_for(params[:segment1], params[:segment2])
      makeblastdb(env_database_dir).scan
      Database.collection = makeblastdb(env_database_dir).formatted_fastas

      sequence_ids = params['sequence_ids'].to_s.split(',').uniq
      database_ids = params['database_ids'].to_s.split(',')

      if sequence_ids.empty?
        status 422
        return 'No sequence ids provided'
      end

      if database_ids.empty?
        status 422
        return 'No database ids provided'
      end

      begin
        sequences = Sequence::Retriever.new(sequence_ids, database_ids, true)
      rescue ValidationError => e
        # A ValidationError already knows what it is: InvalidSequenceIdError and
        # DatabaseUnreachableError both answer 422, because the request is at
        # fault rather than the server. The blanket rescue below used to catch
        # these as well and report them as 500, which contradicted both
        # `http_status` and the two 422 branches just above -- an id that failed
        # validation looked to the caller like a server fault.
        #
        # `more_info` rather than `message`, because `message` on these classes
        # is a fixed sentence and `more_info` is the part that says which ids
        # were rejected. Served as text/plain, so the echoed id is not markup.
        # All three current subclasses carry `more_info`; the check is so that
        # a future one without it degrades to its message rather than raising
        # NoMethodError from inside this rescue and becoming a 500 again.
        status e.http_status
        content_type :text
        return (e.respond_to?(:more_info) && e.more_info) || e.message
      rescue StandardError => e
        # This route is reached by a form submission, so the browser navigates to
        # the response. Return a readable message instead of a stack trace page.
        status 500
        content_type :text
        return "Could not retrieve sequence: #{e.message}"
      end

      send_file(sequences.file.path,
                type: sequences.mime,
                filename: sequences.filename)
    end

    # Download BLAST report in various formats.
    get '/blast/:segment1/:segment2/download/:jid.:type' do
      jid = params["jid"]
      type = params["type"]
      job = Job.fetch(jid)
      halt 404, { error: 'Job not found' }.to_json if job.nil?
      out = BLAST::Formatter.new(job, type)
      halt 404, { error: 'File not found"' }.to_json unless File.exist?(out.filepath)
      send_file out.filepath, filename: out.filename, type: out.mime
    end

    get '/blast/logos/*' do |file|
      serve_public_file('logos', file)
    end

    get '/blast/fonts/*' do |file|
      serve_public_file('fonts', file)
    end

    get '/blast/css/*' do |file|
      serve_public_file('css', file)
    end

    # Named aliases for datasets that sit alongside each other under one MOD, so
    # that a link can be published without a release number in it.
    #
    # SGD ships two in parallel, distinguished only by a trailing letter: the
    # main S. cerevisiae set (R64-5-1m) and the wider fungal set (R64-5-1f).
    # Neither is "newer", so /blast/SGD/ cannot choose between them on version
    # alone and each needs a name of its own.
    DATASET_ALIASES = {
      'SGD' => { 'yeast' => /m\z/, 'fungal' => /f\z/ }
    }.freeze

    # Redirect /blast/:mod/:alias/ to the newest release of that dataset.
    #
    # Declared before the search-page route below so aliases win, and passes
    # through for anything that is not an alias, which is how real version names
    # like R64-5-1m reach their normal handler.
    get '/blast/:mod/:dataset/?' do
      mod = params[:mod]
      pattern = DATASET_ALIASES.dig(mod, params[:dataset].to_s.downcase)
      pass unless pattern

      db_base = File.join(SequenceServer.config[:database_dir], mod)
      pass unless mod =~ /\A[A-Za-z0-9_-]+\z/ && File.directory?(db_base)

      versions = Dir.children(db_base).select do |e|
        e.match?(pattern) &&
          File.directory?(File.join(db_base, e)) &&
          !e.match?(NON_PUBLIC_VERSION_DIR)
      end
      halt 404, 'No databases found' if versions.empty?

      latest = versions.max_by { |v| [v.scan(/\d+/).map(&:to_i), v] }
      redirect "#{external_scheme}://#{request.host_with_port}" \
              "/blast/#{mod}/#{latest}/#{forwarded_query}", 302
    end

    get '/blast/:segment1/:segment2/?' do
      env_database_dir = database_dir_for(params[:segment1], params[:segment2])
      makeblastdb(env_database_dir).scan

      fail NO_BLAST_DATABASE_FOUND, env_database_dir if !makeblastdb(env_database_dir).any_formatted?
      Database.collection = makeblastdb(env_database_dir).formatted_fastas
      Database.each do |database|
        logger.debug "Found #{database.type} database '#{database.title}' at '#{database.path}'"
        if database.non_parse_seqids?
          logger.warn "Database '#{database.title}' was created without using the" \
                      ' -parse_seqids option of makeblastdb. FASTA download will' \
                      " not work correctly (path: '#{database.path}')."
        elsif database.v4?
          logger.warn "Database '#{database.title}' is of older format. Mixing" \
                      ' old and new format databases can be problematic' \
                      "(path: '#{database.path}')."
        end
      end
      erb :search, layout: true
    end

    get '/blast/*' do |file|
      serve_public_file(nil, file)
    end
    # Catches any exception raised within the app and returns JSON
    # representation of the error:
    # {
    #    title: ...,     // plain text
    #    message: ...,   // plain or HTML text
    #    more_info: ..., // pre-formatted text
    # }
    #
    # If the error class defines `http_status` instance method, its return
    # value will be used to set HTTP status. HTTP status is set to 500
    # otherwise.
    #
    # If the error class defines `title` instance method, its return value
    # will be used as title. Otherwise name of the error class is used as
    # title.
    #
    # All error classes should define `message` instance method that provides
    # a short and simple explanation of the error.
    #
    # If the error class defines `more_info` instance method, its return value
    # will be used as more_info, otherwise `backtrace.join("\n")` is used as
    # more_info.
    error 400..500 do
      error = env['sinatra.error']
      return unless error

      # All errors will have a message.
      error_data = { message: error.message }

      # If error object has a title method, use that, or use name of the
      # error class as title.
      error_data[:title] = if error.respond_to? :title
                             error.title
                           else
                             error.class.name
                           end

      # If error object has a more_info method, use that. If the error does not
      # have more_info, use backtrace.join("\n") as more_info -- but only
      # outside production, where a backtrace in the response body hands a
      # visitor the source paths and gem versions of the host.
      #
      # An error class that defines more_info is saying what it wants shown, so
      # that branch is deliberately not gated.
      #
      # Taken from upstream: wurmlab/sequenceserver 6c06cbbc.
      if error.respond_to? :more_info
        error_data[:more_info] = error.more_info
      elsif error.respond_to?(:backtrace) && !settings.production?
        error_data[:more_info] = error.backtrace.join("\n")
      end

      if request.env['HTTP_ACCEPT'].to_s.include?('application/json') || request.path.end_with?('.json')
        status 422
        content_type :json
        error_data.to_json
      else
        content_type :html
        erb :error, locals: { error_data: error_data }, layout: true
      end
    end

    # Get the query sequences, selected databases, and advanced params used.
    def update_searchdata_from_job(searchdata)
      job = fetch_job(params[:job_id])
      return { error: 'Job not found' }.to_json if job.nil?
      return if job.imported_xml_file

      # Only read job.qfile if the caller has not asked for a specific sequence.
      #
      # ?name= counts as asking. A tab that has run a search keeps its job_id
      # in sessionStorage and form.js sends it alongside whatever is in the
      # URL, so opening /blast/SGD/R64-5-1m/?name=ACT1 in that tab used to
      # load the earlier query instead of ACT1. SGD curators hit this on
      # 2026-12-11, and worked around it by opening their links in a new tab.
      #
      # An explicit parameter in the URL is a newer and more specific
      # instruction than a job remembered from earlier, so it wins. The rest
      # of the job is still applied: the databases it searched and its
      # advanced options are what make returning to a job useful, and nothing
      # in the URL contradicts them.
      searchdata[:query] = File.read(job.qfile) unless params[:query] || params[:name]

      # Which databases to pre-select.
      searchdata[:preSelectedDbs] = job.databases

      # job.advanced may be nil in case of old jobs. In this case, we do not
      # override searchdata so that default advanced parameters can be applied.
      # Note that, job.advanced will be an empty string if a user deletes the
      # default advanced parameters from the advanced params input field. In
      # this case, we do want the advanced params input field to be empty when
      # the user hits the back button. Thus we do not test for empty string.
      method = job.method.to_sym
      if job.advanced && job.advanced !=
                         searchdata.dig(:options, method, :default, :attributes).to_a.join(' ')
        searchdata[:options] = searchdata[:options].deep_copy
        searchdata[:options][method]['last search'] = { attributes: [job.advanced] }
      end
    end

    # Resolve the database directory for a /blast/:mod/:version/ request.
    #
    # A retired or mistyped version used to reach makeblastdb, which raised
    # Errno::ENOENT on the missing directory and surfaced as a 500 — so a stale
    # bookmark looked like a server fault rather than a missing page, and the
    # error body carried a backtrace with internal paths in it.
    #
    # The segments are also pattern-checked before being joined into a path.
    # Rack already rejects encoded traversal with a 400, so this is defence in
    # depth rather than the only guard.
    # A release directory may contain dots (R64-5-1m, 8.3.0) but must not start
    # with one. Two reasons. Releases are retired on this volume by renaming
    # them with a leading dot -- .retired-WS295, .retired-WS296, .retired-WS297
    # -- and while the pattern allowed that, all three went on being served in
    # full by every instance, which rather defeated retiring them. And because
    # the dot was in the class, ".." matched too, so segment2 could step up out
    # of the MOD's directory.
    VALID_VERSION_SEGMENT = /\A[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/

    # The root under the MOD and version segments was the literal string
    # "/db" -- the container's mount point -- so the only tree this app could
    # ever serve was the one in a container, and `database_dir` in the config
    # file was read, validated and then ignored by every route. That also left
    # the request side of the app untestable: a spec can point `database_dir`
    # at spec/database, but it cannot create /db.
    #
    # Taking the root from the config changes no deployment: all three
    # instances set `:database_dir: "/db"` in sequenceserver.conf and mount the
    # data there, so the path this builds is the one it has always built.
    def database_dir_for(segment1, segment2)
      not_found unless segment1 =~ /\A[A-Za-z0-9_-]+\z/ &&
                       segment2 =~ VALID_VERSION_SEGMENT

      dir = File.join(SequenceServer.config[:database_dir], segment1, segment2,
                      'databases')
      not_found unless File.directory?(dir)
      dir
    end

    # 404 with a body suited to the route, and without echoing back what was
    # asked for.
    def not_found
      halt 404, request.path_info.end_with?('.json') ? { error: 'Not found' }.to_json : 'Not found'
    end

    def makeblastdb(database_dir)
      @makeblastdb ||= MAKEBLASTDB.new(database_dir)
    end

    # Send a file from public/, or 404.
    #
    # The four asset routes used to do File.join(settings.root, 'public', file)
    # with the splat capture straight from the URL. Mustermann percent-decodes
    # that capture AFTER the server has normalised the path, so `%2F` survives
    # normalisation and then becomes a real separator: GET /blast/..%2FGemfile
    # returned /sequenceserver/Gemfile, and /blast/..%2Flib%2Fsequenceserver%2F
    # routes.rb returned the application source. conf/*.conf went the same way,
    # which is where a credential would live.
    #
    # So resolve the path and require that it is still inside the directory it
    # is supposed to be in. expand_path collapses the `..` segments; the
    # start_with? check is what actually refuses them, and File.file? keeps a
    # directory from being handed to send_file.
    def serve_public_file(subdir, file)
      base = File.expand_path(File.join(*[settings.root, 'public', subdir].compact))
      path = File.expand_path(File.join(base, file))

      unless path.start_with?("#{base}#{File::SEPARATOR}") && File.file?(path)
        logger.warn "Refusing asset request outside #{base}: #{file.inspect}" unless path.start_with?(base)
        halt 404, 'File not found'
      end

      send_file path, disposition: :inline
    end

    # Longest a ?name= lookup may spend scanning databases that have no name
    # index. Scanning reads deflines out of a database until one matches; on the
    # SGD fungal set that is ~100 coding databases and ~1.3M entries, so a miss
    # has to read all of them. The cap keeps an unauthenticated request from
    # running unbounded on databases built before agr_blastdb_manager started
    # emitting indexes.
    NAME_LOOKUP_BUDGET_SECONDS = 15

    # Written next to each BLAST database by agr_blastdb_manager: a JSON object
    # mapping a lower-cased identifier (accession, locus tag or gene symbol) to
    # the accession to retrieve. An empty object means the database holds no
    # names, which is different from having no index at all.
    NAME_INDEX_SUFFIX = '.names.json'

    # Written beside the index above, mapping the same lower-cased key to the
    # spelling the source database actually uses: {"dll": "Dll", "cg2759":
    # "CG2759"}. Only keys whose spelling differs from the key appear in it.
    #
    # A separate file rather than a richer value in the index, for two reasons.
    # The index is the hot path -- a gene search checks the raw text of every
    # index in the deployment, 928 MB of them on FlyBase -- so anything added
    # to it is paid on every search, whereas this is read only for the few
    # databases a search actually matches. And the index keeps its exact
    # existing shape, so a deployment running older code goes on resolving
    # ?name= against it unchanged.
    NAME_DISPLAY_SUFFIX = '.names.display.json'

    # What `?type=` may say to ask for the protein sequence.
    #
    # `pep` is SGD's spelling, and it is the one that matters: yeastgenome.org
    # gene pages link to /blast-sgd?name=ACT1&type=pep and /blast-fungal the
    # same way, so those links are expected to work here unchanged when SGD
    # switches over. It was absent until 2026-12-02, and the failure was silent
    # rather than loud: an unrecognised type falls through to DNA, so
    # ?name=YFL039C&type=pep returned the 1,128 nt gene where the caller asked
    # for the 376 aa protein.
    #
    # The others are kept because they already worked and something may be
    # using them.
    PROTEIN_TYPE_ALIASES = %w[protein prot pep peptide aa].freeze

    # The scheme a client should use to come back to us.
    #
    # Not request.scheme. Dev and prod sit behind TLS terminators that speak
    # plain HTTP to the container, so the request says http and a Location
    # built from it sends the browser to http://www.alliancegenome.org/...,
    # which then 301s to https. SGD reported that extra hop on every click on
    # 2026-12-11.
    #
    # The four tests are the ones the POST redirect had inlined at :267 under
    # the comment "same protocol detection logic as templates", which
    # views/layout.erb also carries. Extracted here so the three agree by
    # construction rather than by having been written the same way.
    def external_scheme
      return 'https' if request.env['HTTP_X_FORWARDED_PROTO'] == 'https'
      return 'https' if request.port == 443
      return 'https' if ENV['HTTPS'] == 'on'
      return 'https' if request.host.include?('alliancegenome.org')

      request.scheme
    end

    # The request's query string, ready to append to a redirect target.
    #
    # Both /blast/:mod/ redirects dropped it, so SGD's release-independent
    # links lost their parameters: /blast/SGD/?name=ACT1 landed on
    # /blast/SGD/R64-5-1m/ with an empty query box. SGD reported it as a 404
    # on 2026-12-11; it was a 302 that discarded the question.
    #
    # Rebuilt from Sinatra's parsed params rather than passed through as
    # request.query_string, so that what is forwarded is what the server
    # understood, and anything it did not parse cannot ride along into a
    # Location header.
    def forwarded_query
      forwarded = params.reject { |k, _| %w[mod segment1 segment2 splat captures].include?(k) }
      return '' if forwarded.empty?

      "?#{URI.encode_www_form(forwarded)}"
    end

    # What `?type=` may say to ask for the genomic sequence, introns included.
    #
    # SGD curators wanted a one-click BLAST of the genomic sequence for the
    # roughly 300 intron-containing genes, and asked for this on 2026-12-07.
    # ACT1 is the example: the CDS is 1,128 nt and the genomic span is 1,437.
    GENOMIC_TYPE_ALIASES = %w[genomic genome gdna].freeze

    # Database titles holding whole-gene genomic sequence rather than CDS.
    #
    # SGD already publishes both, as ORFs_with_introns (6,716 sequences, 11,966
    # index keys) and RNA_coding_with_introns (430 sequences, 605 keys), so
    # `?type=genomic` needs no new data and no coordinate arithmetic. Verified:
    # ACT1 in ORFs_with_introns is 1,437 nt, the figure SGD quotes, against
    # 1,128 in ORF_coding.
    #
    # Both are needed. The ORF set does not carry a tRNA such as YNCN0020C and
    # the RNA set does not carry ACT1, so a lookup that preferred one alone
    # would answer half the cases.
    GENOMIC_TITLE = /with_introns/i.freeze

    # Database titles that name a deployment's reference organism, preferred by
    # a ?name= lookup over the other organisms beside it.
    #
    # Only SGD's fungal deployment has the problem today: 312 databases of
    # which 3 are S. cerevisiae, against a main SGD deployment that is
    # cerevisiae throughout. WB and FB carry many species too, but neither is
    # linked to by ?name= from a MOD gene page, so neither has a reference to
    # prefer. Adding one is adding a pattern here.
    REFERENCE_ORGANISM_TITLE = /S_cerevisiae|S288C/i.freeze

    # Deployments whose ?name= lookups read a sibling's databases first.
    #
    # SGD's fungal deployment cannot answer a ?name= lookup for two of the
    # three things yeastgenome.org links with. Its protein deflines carry no
    # [gene=] or [locus_tag=] tag at all, reading
    # "Coq21p [Saccharomyces cerevisiae S288C]", and their name indexes hold
    # RefSeq accessions with no symbols, so ?type=protein finds nothing; and it
    # has no non-coding databases, so a tRNA such as YNCN0020C finds nothing
    # either. SGD reported both on 2026-12-05, since their gene pages link to
    # /blast-fungal with a systematic name for 8,076 loci and with
    # ?type=protein for 6,719 of them.
    #
    # The sibling R64-5-1m deployment is SGD's own cerevisiae data and already
    # resolves all three cases, so the lookup reads its databases rather than
    # reindexing the fungal set's 104 protein databases. SGD proposed this.
    #
    # It is consulted FIRST, not as a fallback, which is the 2026-12-08
    # revision. The fungal set has its own cerevisiae coding database, so a
    # local-first lookup answered ?name=ACT1 from it and the sibling never ran:
    # SGD's gene pages got the RefSeq record NC_001138.5_cds_NP_116614.1 where
    # they wanted >YFL039C ACT1 SGDID:S000001855. The fungal set still answers
    # for everything the sibling does not have, which is every gene of the
    # other 300-odd fungi.
    #
    # The alternative was their new backend.yeastgenome.org/locus/{name}/
    # blast_sequence endpoint, which also answers all three. Not taken: it puts
    # a third-party HTTP call on a page load, where this reads files already on
    # the volume. Worth revisiting if the fungal and main releases ever drift
    # apart, since the fallback assumes they describe the same genes.
    #
    # Keyed on [mod, version]. Nothing else needs it today, and a fallback is
    # a claim that two deployments describe the same organism, so it is listed
    # rather than guessed.
    NAME_LOOKUP_PREFERRED = {
      %w[SGD R64-5-1f] => %w[SGD R64-5-1m]
    }.freeze

    # Resolve a ?name= lookup against the preferred sibling's databases.
    #
    # Database.collection is thread-local while serving a request
    # (database.rb:187-196), so swapping it here is invisible to every other
    # request. It is restored before returning, because the caller goes on to
    # build the response from it.
    def lookup_sequence_in_preferred(mod, version, name, type)
      target = NAME_LOOKUP_PREFERRED[[mod, version]]
      return nil unless target

      # Built here rather than through database_dir_for, which answers a
      # missing directory with `not_found`. That is a Sinatra `throw :halt`
      # rather than an exception, so it cannot be rescued and would turn an
      # undeployed sibling into a 404 for the whole search page. A missing
      # sibling is not an error: the lookup found nothing, which is what it
      # would have reported anyway.
      preferred_dir = File.join(SequenceServer.config[:database_dir], target[0],
                                target[1], 'databases')
      return nil unless File.directory?(preferred_dir)

      # A scanner of its own, not makeblastdb(preferred_dir). That helper
      # memoises on @makeblastdb and ignores its argument
      # (routes.rb:615-617), so asking it for a second directory hands back
      # the first one's scanner and the collection never changes. The first
      # version of this method did exactly that and the lookup silently did
      # nothing.
      scanner = MAKEBLASTDB.new(preferred_dir)
      scanner.scan
      return nil unless scanner.any_formatted?

      saved = Database.all
      begin
        Database.collection = scanner.formatted_fastas
        lookup_sequence_by_name(name, type, preferred_dir)
      ensure
        Database.collection = saved
      end
    end

    # Resolve a gene name or locus tag (e.g. YFL039C) to a FASTA sequence, so
    # that /blast/SGD/<version>/?name=YFL039C&type=dna can prefill the query
    # box. `type=pep` asks for the protein; see PROTEIN_TYPE_ALIASES.
    def lookup_sequence_by_name(name, type, _database_dir)
      return nil unless name =~ /\A[a-zA-Z0-9_\-.]+\z/

      want_protein = PROTEIN_TYPE_ALIASES.include?(type.to_s.downcase)
      want_genomic = GENOMIC_TYPE_ALIASES.include?(type.to_s.downcase)
      key = name.downcase
      search_pattern = /\[locus_tag=#{Regexp.escape(name)}\]|\[gene=#{Regexp.escape(name)}\]/
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + NAME_LOOKUP_BUDGET_SECONDS

      candidates = Database.select { |db| want_protein == (db.type == 'protein') }

      # A genomic request is answered only from a genomic database.
      #
      # Silently serving the CDS instead would be the worst outcome: SGD is
      # adding a "BLASTN (genomic)" link to the ~300 intron-containing genes,
      # so a curator clicking it would BLAST 1,128 nt believing it to be the
      # 1,437 nt genomic span, with nothing on the page to say otherwise. An
      # empty box is visible; a plausible wrong sequence is not.
      #
      # Returning nil here is also what lets the fungal deployment answer at
      # all. Its own cerevisiae coding database would otherwise match first and
      # the fallback to SGD's R64-5-1m, which does have the intron databases,
      # would never run.
      if want_genomic
        candidates = candidates.select { |db| db.title.to_s.match?(GENOMIC_TITLE) }
        return nil if candidates.empty?
      end

      # Order decides the answer, not just the cost, so both keys matter.
      #
      # gene= and locus_tag= tags only occur on coding-sequence deflines, so
      # coding databases come first; a hit then usually costs one lookup
      # instead of many.
      #
      # The reference organism comes first within that, because a gene symbol
      # is not unique across a multi-organism deployment. SGD's fungal set has
      # 208 nucleotide databases and many carry an ACT1, so whichever was
      # scanned first won: ?name=ACT1 on R64-5-1f answered with
      # NC_032089.1_cds_XP_019330727 from another fungus. A systematic name hid
      # the problem, since only S. cerevisiae has a YFL039C. SGD reported it on
      # 2026-12-03, because their gene pages link here expecting the S288C
      # sequence.
      #
      # Keyed on the title rather than a config field: the reference organism
      # of a deployment is not declared anywhere, and the deployments that
      # need this name their reference databases after it.
      # ?type=genomic inverts the first key rather than adding a filter, so a
      # deployment with no intron databases still answers from its CDS ones
      # instead of answering nothing. That is the honest fallback: a gene with
      # no intron has the same sequence either way, and one with an intron is
      # better served the CDS than an empty box.
      reference = REFERENCE_ORGANISM_TITLE
      candidates.sort_by! do |db|
        title = db.title.to_s
        intron = title.match?(GENOMIC_TITLE)
        # Both keys are always present and always integers, so the sort is one
        # shape regardless of want_genomic. An earlier version returned an
        # Integer in one branch and an Array in the other, which happened to
        # work because want_genomic is fixed within a call, and would have
        # raised the moment anything compared across the two.
        #
        # A CDS lookup pushes the intron databases last rather than excluding
        # them: a gene without an intron has the same sequence either way, so
        # a deployment with no CDS database still answers instead of returning
        # an empty box. The genomic direction is filtered above instead, where
        # a wrong answer would be worse than none.
        [intron ? 1 : 0,
         title.match?(/coding|cds/i) ? 0 : 1,
         title.match?(reference) ? 0 : 1,
         title]
      end

      candidates.each do |db|
        index = name_index_for(db)

        if index
          # An index is authoritative for its database: a miss here needs no scan.
          accession = index[key]
        else
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            logger.warn "?name= lookup for #{name} gave up after #{NAME_LOOKUP_BUDGET_SECONDS}s"
            break
          end
          accession = scan_database_for_name(db, search_pattern)
        end

        next unless accession
        next unless accession =~ SequenceServer::BLAST::VALID_SEQUENCE_ID

        sequence = db.retrieve(accession)
        return sequence unless sequence.nil? || sequence.empty?
      end

      nil
    end

    # Most matches a gene search returns. A symbol hitting more than this is not
    # something a person will pick from a list anyway.
    GENE_SEARCH_LIMIT = 50

    # How many near-misses any ONE database may contribute. Exact hits ignore
    # this; it only stops a database with thousands of symbols sharing a prefix
    # from crowding every other database out of the list.
    GENE_SEARCH_PER_DATABASE = 8

    # "Genus species" for each database, keyed by database title.
    #
    # A database carries no organism of its own: its categories are the tree
    # grouping, which on SGD's fungal set is a clade such as
    # "Agaricomycetes_mushrooms_allies" rather than a species. The config does
    # carry one, and sanitising its blast_title the way the build does yields the
    # database title exactly -- verified at 100% across SGD, FB, WB and ZFIN.
    # Where a release's environment.json lives. One definition, because the two
    # callers had the path written out separately and both hardcoded the app's
    # location inside the container image.
    def environment_file_path(segment1, segment2)
      File.join(settings.root, 'public', 'environments', segment1, segment2,
                'environment.json')
    end

    def organism_by_title(segment1, segment2)
      path = environment_file_path(segment1, segment2)
      return {} unless File.exist?(path)

      entries = JSON.parse(File.read(path))['data'] || []
      entries.each_with_object({}) do |entry, map|
        title = entry['blast_title'].to_s.gsub(/\W+/, '_').gsub(/\A_|_\z/, '')
        next if title.empty?

        organism = [entry['genus'], entry['species']].compact.join(' ').strip
        map[title] = organism unless organism.empty?
      end
    rescue JSON::ParserError, SystemCallError => e
      logger.warn "Could not read organisms from #{path}: #{e.message}"
      {}
    end

    # Databases whose name index contains this symbol, with the accession it
    # maps to.
    #
    # Parsing every index in a deployment costs over a second -- 312 files and
    # 146 MB on SGD's fungal set -- and almost none of them contain any given
    # symbol. So the raw text is checked for the key first and only the few that
    # match are parsed. Measured on this host that takes a search from 1.2s to
    # 0.19s.
    def gene_search_candidates(query, organisms)
      prefix = query.downcase
      # Keys are quoted in the JSON, so this finds any key STARTING with what
      # was typed -- which is the point: nobody knows a symbol exactly, and the
      # first report of this box was someone typing ACT and being told no such
      # gene exists while ACT1 sat in the index.
      needle = %("#{prefix})
      exact = []
      partial = []

      Database.all.each do |db|
        path = "#{db.name}#{NAME_INDEX_SUFFIX}"
        next unless File.exist?(path)

        raw = File.read(path)
        next unless raw.include?(needle)

        index = begin
          JSON.parse(raw)
        rescue JSON::ParserError
          next
        end

        # Loaded on the first hit, not here: the needle above is matched
        # against the raw text, where it can equally well land on a value's
        # opening quote, so a database that passed it may still have no key
        # starting with the prefix and nothing to label.
        display = nil

        # Per database, not globally. Capping as we go across all databases
        # meant one of them could fill the whole list: searching "w" on FlyBase
        # returned fifty protein hits and never reached the transcripts, so the
        # box looked as though FlyBase had no nucleotide genes at all.
        taken = 0
        index.each do |name, accession|
          next unless name.start_with?(prefix)
          # A database built without -parse_seqids has no real accessions:
          # blastdbcmd hands back the synthetic ordinal "BL_ORD_ID:0" instead,
          # and the backfill wrote those into the index as though they were
          # accessions. 762 of the 2,387 deployed indexes are like this. Such a
          # candidate cannot be retrieved, so offering it gives the user a row
          # that fails when clicked. Worse, on ZFIN they crowd out everything
          # else. Skip them, which puts the box back to honestly having no
          # answer for those databases.
          #
          # Checked against this pattern rather than VALID_SEQUENCE_ID: that
          # one allows ':' and so accepts "BL_ORD_ID:0" quite happily.
          next if accession.to_s.start_with?(SequenceServer::BLAST::BL_ORD_ID_PREFIX)

          display ||= display_names_for(db)

          candidate = {
            # Keys are lower-cased so a lookup can be case-insensitive, which
            # left the list showing "dll" for Dll and "cg2759" for CG2759.
            # Where the source spells it differently, show that spelling.
            symbol: display[name] || name,
            accession: accession,
            database_id: db.id,
            database_title: db.title,
            type: db.type,
            organism: organisms[db.title]
          }

          if name == prefix
            # An exact hit is never dropped: it is what the user typed, and it
            # must survive however many near-misses share its prefix.
            exact << candidate
          else
            next if taken >= GENE_SEARCH_PER_DATABASE
            partial << candidate
            taken += 1
          end
        end
      end

      # Ordered on the lower-cased spelling, so that showing a database's own
      # capitalisation does not reorder the list: sorting "CG2759" by its bytes
      # would put it ahead of every lower-cased symbol.
      partial.sort_by! { |c| [c[:symbol].length, c[:symbol].downcase] }
      (exact + partial).first(GENE_SEARCH_LIMIT)
    end

    # The spelling each name is written with in the source database, keyed by
    # the index's lower-cased key. Empty where the file is absent, which is
    # every database built before it was emitted -- callers then fall back to
    # the key, i.e. to the behaviour before this file existed.
    def display_names_for(db)
      path = "#{db.name}#{NAME_DISPLAY_SUFFIX}"
      return {} unless File.exist?(path)

      names = JSON.parse(File.read(path))
      names.is_a?(Hash) ? names : {}
    rescue JSON::ParserError, SystemCallError => e
      logger.warn "Ignoring unreadable display-name file #{path}: #{e.message}"
      {}
    end

    # Read the name index sitting next to a BLAST database, or nil when the
    # database was built before indexes were emitted (callers then fall back to
    # scanning). Deliberately not cached: the indexes across a MOD are far larger
    # than any one lookup needs, and parsing one is milliseconds.
    def name_index_for(db)
      path = "#{db.name}#{NAME_INDEX_SUFFIX}"
      return nil unless File.exist?(path)

      index = JSON.parse(File.read(path))
      index.is_a?(Hash) ? index : nil
    rescue JSON::ParserError, SystemCallError => e
      logger.warn "Ignoring unreadable name index #{path}: #{e.message}"
      nil
    end

    # Stream deflines out of a BLAST database looking for a gene name or locus
    # tag, returning the accession of the first match.
    #
    # blastdbcmd is spawned without a shell: database paths and accessions are
    # passed as argv entries so they can never be parsed as shell syntax.
    def scan_database_for_name(db, search_pattern)
      env = {}
      bin = SequenceServer.config[:bin]
      env['PATH'] = "#{bin}:#{ENV.fetch('PATH', '')}" if bin

      argv = ['blastdbcmd', '-db', db.name, '-entry', 'all', '-outfmt', '%a %t']
      IO.popen([env, *argv], err: File::NULL) do |io|
        io.each_line do |line|
          # Closing the pipe on a match stops blastdbcmd rather than reading the
          # rest of the database.
          return line.split(/\s/, 2).first if line.match?(search_pattern)
        end
      end
      nil
    rescue SystemCallError, IOError
      nil
    end

    def display_large_result_warning?(xml_file_size)
      threshold = SequenceServer.config[:large_result_warning_threshold].to_i
      return false unless threshold.positive?

      return false if params[:bypass_file_size_warning] == 'true'

      xml_file_size > threshold
    end

    def large_result_warning_payload(jid)
      {
        user_warning: 'LARGE_RESULT',
        download_links: [
          { name: 'Standard Tabular Report', url: "download/#{jid}.std_tsv" },
          { name: 'Full Tabular Report', url: "/download/#{jid}.full_tsv" },
          { name: 'Results in XML', url: "/download/#{jid}.xml" },
          { name: 'Pairwise', url: "/download/#{jid}.pairwise" },
        ]
      }
    end

    # Content digests for the asset URLs, keyed on path. Assets do not change
    # under a running container, so this is computed once; the stat guard below
    # keeps it correct when they do, as in development.
    ASSET_VERSIONS = {}
    ASSET_VERSIONS_MUTEX = Mutex.new

    helpers do
      def root_path_prefix
        settings.root_path_prefix.to_s
      end

      # A short digest of an asset's contents, to key its URL on.
      #
      # The bundles are served from fixed paths with no Cache-Control and no
      # ETag, so a browser has nothing to go on but heuristic freshness and can
      # hold a stale copy for hours. The server answers If-Modified-Since
      # correctly; the browser simply does not ask. A CSS change deployed to dev
      # was invisible for exactly this reason.
      #
      # Keying the URL on the content means a changed file is a changed URL,
      # which no cache can serve stale, while an unchanged one keeps its URL and
      # stays cached.
      #
      # This replaces SequenceServer::VERSION, which was doing the job on some
      # of these URLs but cannot: it is the upstream release number, and does
      # not move when the fork rebuilds its bundles. It had sat at 3.1.4 across
      # every deployment the fork has made.
      def asset_version(relative_path)
        path = File.join(settings.root, 'public', relative_path)
        stat = File.stat(path)
        signature = [stat.mtime.to_i, stat.size]

        ASSET_VERSIONS_MUTEX.synchronize do
          cached = ASSET_VERSIONS[path]
          return cached[:digest] if cached && cached[:signature] == signature

          digest = Digest::SHA256.file(path).hexdigest[0, 12]
          ASSET_VERSIONS[path] = { signature: signature, digest: digest }
          digest
        end
      rescue SystemCallError, IOError => e
        # A missing or unreadable asset must not take the whole page down. Fall
        # back to the release number, which is what these URLs carried before.
        logger.warn "Could not digest asset #{relative_path}: #{e.message}"
        SequenceServer::VERSION
      end
    end

    private

    def fetch_job(job_id)
      Job.fetch(job_id)
    end
  end
end
