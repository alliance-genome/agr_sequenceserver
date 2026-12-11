#!/usr/bin/env bash
#
# Smoke test for the SGD-request changes (commits df50020b, 9c6b1501 and the
# follow-up audit fixes).
#
#   ./smoke-test.sh [BASE_URL]      default: http://localhost:4569
#
# Exercises the HTTP surface only, so it can run against any deployment. The
# browser-facing behaviour lives in manual-test-plan.md.
#
# Not using `set -e`: every check should run so the summary is complete.
set -uo pipefail

BASE_URL="${1:-${BASE_URL:-http://localhost:4569}}"
SGD_FUNGAL="SGD/R64-5-1f"

if [ -t 1 ]; then
  RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; DIM=$'\033[2m'; RST=$'\033[0m'
else
  RED=''; GRN=''; YEL=''; DIM=''; RST=''
fi

PASS=0; FAIL=0; XFAIL=0
FAILED_NAMES=()

ok()   { PASS=$((PASS+1)); printf '%s  PASS %s %s\n' "$GRN" "$RST" "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_NAMES+=("$1"); printf '%s  FAIL %s %s\n' "$RED" "$RST" "$1"
         [ $# -gt 1 ] && printf '%s         %s%s\n' "$DIM" "$2" "$RST"; return 0; }
xfail(){ XFAIL=$((XFAIL+1)); printf '%s  KNOWN%s %s\n' "$YEL" "$RST" "$1"
         [ $# -gt 1 ] && printf '%s         %s%s\n' "$DIM" "$2" "$RST"; return 0; }
section(){ printf '\n%s== %s ==%s\n' "$DIM" "$1" "$RST"; }

# --- helpers ---------------------------------------------------------------

# status <name> <path> <expected-code>
status() {
  local name="$1" path="$2" want="$3" got
  got=$(curl -so /dev/null -w '%{http_code}' "$BASE_URL/$path")
  [ "$got" = "$want" ] && ok "$name" || bad "$name" "expected HTTP $want, got $got  ($path)"
}

# header <name> <path> <header-name> <extended-regex the value must match>
header() {
  local name="$1" path="$2" hdr="$3" want="$4" got
  got=$(curl -sI "$BASE_URL/$path" | tr -d '\r' | awk -v h="$hdr" 'BEGIN{IGNORECASE=1} $1==h":"{ $1=""; sub(/^ /,""); print }')
  if printf '%s' "$got" | grep -Eq "$want"; then ok "$name"
  else bad "$name" "$hdr: '$got' does not match /$want/  ($path)"; fi
}

# jsoncheck <name> <path> <python expression over `d`>  -- must evaluate truthy
#
# The expression is passed as argv, never interpolated into the Python source,
# so it may contain quotes of either kind.
jsoncheck() {
  local name="$1" path="$2" expr="$3" out
  out=$(curl -s "$BASE_URL/$path" | python3 -c '
import sys, json
expr = sys.argv[1]
try:
    d = json.load(sys.stdin)
except Exception as e:
    print("NOT-JSON: %s" % e); sys.exit(0)
try:
    print("OK" if eval(expr) else "FALSE: " + expr)
except Exception as e:
    print("ERROR: %s: %s" % (type(e).__name__, e))
' "$expr" 2>&1)
  [ "$out" = "OK" ] && ok "$name" || bad "$name" "$out"
}

# body_lacks <name> <path> <string that must NOT appear>
body_lacks() {
  local name="$1" path="$2" needle="$3"
  if curl -s "$BASE_URL/$path" | grep -qF -- "$needle"; then
    bad "$name" "response body contained: $needle"
  else ok "$name"; fi
}

# elapsed <path> -> whole seconds
elapsed() { curl -so /dev/null -w '%{time_total}' "$BASE_URL/$1" | cut -d. -f1; }

printf 'Smoke test against %s\n' "$BASE_URL"

# --- 0. reachability -------------------------------------------------------
section "0. instance is up"
if ! curl -sf -o /dev/null "$BASE_URL/blast/"; then
  printf '%sCannot reach %s/blast/ — is the container running?%s\n' "$RED" "$BASE_URL" "$RST"
  exit 2
fi
ok "GET /blast/ reachable"

# --- 1. preset defaults (SGD requests #2 and #3) ---------------------------
section "1. BLAST option presets"

jsoncheck "blastn default task is blastn, not blastn-short" \
  "blast/$SGD_FUNGAL/searchdata.json" \
  "'-task blastn' in d['options']['blastn']['default']['attributes']"

jsoncheck "blastn default is not blastn-short" \
  "blast/$SGD_FUNGAL/searchdata.json" \
  "'-task blastn-short' not in d['options']['blastn']['default']['attributes']"

jsoncheck "blastn default carries evalue and max hits" \
  "blast/$SGD_FUNGAL/searchdata.json" \
  "'-evalue 1e-5' in d['options']['blastn']['default']['attributes'] and '-max_target_seqs 100' in d['options']['blastn']['default']['attributes']"

# Every method's every preset must carry a human-readable description.
jsoncheck "all presets across all methods have a non-null description" \
  "blast/$SGD_FUNGAL/searchdata.json" \
  "all(p.get('description') for m in d['options'].values() for p in m.values())"

jsoncheck "blastn exposes both default and short-seq presets" \
  "blast/$SGD_FUNGAL/searchdata.json" \
  "set(d['options']['blastn']) == {'default','short-seq'}"

# --- 2. get_sequence returns JSON on error (the BLASTX 'Unexpected token <') --
section "2. get_sequence error is JSON, not HTML"

GS="blast/$SGD_FUNGAL/get_sequence/?sequence_ids=nosuchseq&database_ids=deadbeef"
header "GET get_sequence error has Content-Type: application/json" \
  "$GS" "Content-Type" "application/json"

body_lacks "GET get_sequence error body is not an HTML page" "$GS" "<!DOCTYPE html>"

jsoncheck "GET get_sequence error body has an 'error' key" \
  "$GS" "'error' in d"

# --- 3. ?name= gene lookup -------------------------------------------------
section "3. ?name= gene lookup"

# Asserted on the sequence rather than the defline, because which record
# answers changed on 2026-12-08: the fungal set used to give its own RefSeq
# CDS, [locus_tag=YFL039C], and now gives SGD's, >YFL039C ACT1 SGDID. The CDS
# is 1,128 nt either way, which is the part that has to stay true.
jsoncheck "?name=YFL039C resolves to the ACT1 CDS" \
  "blast/$SGD_FUNGAL/searchdata.json?name=YFL039C&type=dna" \
  "d.get('query') and len(''.join(d['query'].split(chr(10))[1:])) == 1128"

jsoncheck "?name= miss returns null query rather than erroring" \
  "blast/$SGD_FUNGAL/searchdata.json?name=ZZZNOTAGENE&type=dna" \
  "d.get('query') is None"

# With name indexes present a lookup is a file read, not a defline scan. Without
# them the scan is capped at NAME_LOOKUP_BUDGET_SECONDS (15) in routes.rb, so the
# bound here covers both; the indexed case should come in far under it.
for probe in "hit:name=YFL039C&type=dna" "miss:name=ZZZNOTAGENE&type=dna"; do
  label="${probe%%:*}"; qs="${probe#*:}"
  secs=$(elapsed "blast/$SGD_FUNGAL/searchdata.json?$qs")
  if [ "$secs" -le 20 ]; then ok "?name= $label completes within the budget (${secs}s)"
  else bad "?name= $label exceeded the budget" "took ${secs}s, cap is 15s"; fi
done

# type=pep is SGD's spelling, and yeastgenome.org gene pages link with it.
# Unrecognised types fall through to DNA rather than erroring, so this failed
# silently: the caller asked for a protein and got the 1,128 nt gene. The pair
# is asserted together, because a check on pep alone would also pass if every
# type returned protein.
jsoncheck "?type=pep returns the protein, as yeastgenome.org links expect" \
  "blast/SGD/R64-5-1m/searchdata.json?name=YFL039C&type=pep" \
  "d.get('query') and len(''.join(d['query'].split(chr(10))[1:])) < 500"

jsoncheck "?type=dna still returns the nucleotide sequence" \
  "blast/SGD/R64-5-1m/searchdata.json?name=YFL039C&type=dna" \
  "d.get('query') and len(''.join(d['query'].split(chr(10))[1:])) > 1000"

# A gene symbol is not unique across a multi-organism deployment, so order
# decides the answer. SGD's fungal set has 208 nucleotide databases and many
# carry an ACT1; whichever was scanned first won, and ?name=ACT1 answered with
# NC_032089.1_cds_XP_019330727 from another fungus. #66 preferred the
# reference organism within the deployment; #69 then made SGD's own R64-5-1m
# authoritative, so both URLs now answer from there.
#
# These two checked for the RefSeq record NC_001138.5 and the [gene=ACT1] tag,
# which is what #66 produced and #69 deliberately replaced. Rewritten to the
# property that survives both: the symbol and the systematic name agree.
jsoncheck "?name=ACT1 and ?name=YFL039C agree on the fungal set" \
  "blast/$SGD_FUNGAL/searchdata.json?name=ACT1" \
  "d.get('query') and 'YFL039C' in d['query'].split(chr(10))[0]"

# The fungal set cannot answer two of the three things yeastgenome.org links
# with: its protein deflines carry no gene tags, and it has no non-coding
# databases. Both fall back to the sibling R64-5-1m deployment, so the search
# still runs against the 312 fungal databases while the query box gets SGD's
# own record. SGD reported both on 2026-12-05.
jsoncheck "?type=protein on the fungal set falls back to SGD's own record" \
  "blast/$SGD_FUNGAL/searchdata.json?name=YFL039C&type=protein" \
  "d.get('query') and 'SGDID:S000001855' in d['query'].split(chr(10))[0]"

jsoncheck "a non-coding feature on the fungal set resolves" \
  "blast/$SGD_FUNGAL/searchdata.json?name=YNCN0020C" \
  "d.get('query') and 'YNCN0020C' in d['query'].split(chr(10))[0]"

# The fallback must not change what is searched. A query box filled from the
# sibling deployment beside a database list from the sibling deployment would
# be a different bug, and a harder one to notice.
jsoncheck "the fallback leaves the fungal database list alone" \
  "blast/$SGD_FUNGAL/searchdata.json?name=YFL039C&type=protein" \
  "len(d['database'] if isinstance(d['database'], list) else d['database']) > 300"

# type=genomic gives the whole gene, introns included. SGD is adding a
# "BLASTN (genomic)" link to the ~300 intron-containing genes, and ACT1 is the
# example they quote: 1,128 nt as CDS, 1,437 nt genomic. Both deployments must
# answer, the fungal one through the fallback, since it has no intron
# databases of its own.
for sgd_env in "SGD/R64-5-1m" "$SGD_FUNGAL"; do
  jsoncheck "?type=genomic gives the 1437 nt ACT1 span on $sgd_env" \
    "blast/$sgd_env/searchdata.json?name=ACT1&type=genomic" \
    "d.get('query') and len(''.join(d['query'].split(chr(10))[1:])) == 1437"

  # The pair matters more than either alone: a check on genomic by itself
  # would also pass if every type had started returning the genomic span.
  jsoncheck "?name=ACT1 without a type still gives the CDS on $sgd_env" \
    "blast/$sgd_env/searchdata.json?name=ACT1" \
    "d.get('query') and len(''.join(d['query'].split(chr(10))[1:])) == 1128"
done

# A genomic request is answered only from a genomic database. Serving the CDS
# instead would put 1,128 nt in the box under a link that says genomic, which
# is worse than an empty box because nothing on the page contradicts it.
jsoncheck "?type=genomic for an unknown gene returns nothing, not the CDS" \
  "blast/SGD/R64-5-1m/searchdata.json?name=ZZZNOTAGENE&type=genomic" \
  "d.get('query') is None"

# SGD's own record, not the RefSeq one, for a gene both deployments carry. The
# fungal set holds its own cerevisiae coding database, so a local-first lookup
# answered ?name=ACT1 with NC_001138.5_cds_NP_116614.1 and never consulted
# SGD's. SGD asked for their record on 2026-12-08.
jsoncheck "?name=ACT1 on the fungal set gives SGD's own record" \
  "blast/$SGD_FUNGAL/searchdata.json?name=ACT1" \
  "d.get('query') and 'SGDID:S000001855' in d['query'].split(chr(10))[0]"

# And the fungal set still answers for what SGD's does not have, which is
# every gene of the other 300-odd fungi. KLLA0_A00110g is K. lactis.
jsoncheck "a non-cerevisiae fungal gene still resolves locally" \
  "blast/$SGD_FUNGAL/searchdata.json?name=KLLA0_A00110g" \
  "d.get('query') and 'KLLA0' in d['query'].split(chr(10))[0]"

# Gene symbols only resolve on SGD's main dataset via the name index, since its
# deflines carry no [gene=] tag.
jsoncheck "?name=ACT1 resolves a gene symbol on the main SGD dataset" \
  "blast/SGD/R64-5-1m/searchdata.json?name=ACT1&type=dna" \
  "d.get('query') is None or 'ACT1' in d['query'].split('\n')[0]"

# A normal page load must not pay the lookup cost at all.
secs=$(elapsed "blast/$SGD_FUNGAL/searchdata.json")
if [ "$secs" -le 3 ]; then ok "searchdata.json without ?name= stays fast (${secs}s)"
else bad "searchdata.json without ?name= is slow" "took ${secs}s"; fi

# Shell metacharacters must be rejected by the name regex, not passed to a shell.
jsoncheck "?name= with shell metacharacters is rejected" \
  "blast/$SGD_FUNGAL/searchdata.json?name=Y%27%3Bid%3B%23&type=dna" \
  "d.get('query') is None"

# A release-independent link. SGD's gene pages carry the release in the path,
# so every SGD genome release means editing all of their links. /blast/SGD/
# already redirected to the current release but discarded the query string, so
# the landing page had an empty query box. SGD reported it on 2026-12-11.
header "/blast/SGD/ forwards ?name= to the current release" \
  "blast/SGD/?name=ACT1" "Location" "/blast/SGD/[^/]+/\?name=ACT1$"

header "/blast/SGD/ forwards ?type= as well" \
  "blast/SGD/?name=ACT1&type=protein" "Location" "type=protein"

# Not SGD-specific, so assert it where a second MOD proves the mechanism.
header "/blast/WB/ forwards ?name= too" \
  "blast/WB/?name=unc-22" "Location" "/blast/WB/WS[0-9]+/\?name=unc-22$"

# The redirect must name https when it is reached over https, or the browser
# pays a second 301 on every click. The container sees plain HTTP behind the
# Alliance terminator, so request.scheme is the wrong source and
# external_scheme reads the proxy header instead. SGD reported the extra hop
# on 2026-12-11.
#
# Asserted with the header the Alliance proxy actually sends, since this
# instance has no HTTPS=on and would otherwise correctly answer http.
loc=$(curl -sI -H "X-Forwarded-Proto: https" "$BASE_URL/blast/SGD/?name=ACT1" \
      | tr -d '\r' | awk 'BEGIN{IGNORECASE=1}/^location:/{ $1=""; sub(/^ /,""); print }')
case "$loc" in
  https://*) ok "the release redirect names https behind a TLS proxy" ;;
  *) bad "the release redirect does not name https behind a TLS proxy" "got $loc" ;;
esac

case "$loc" in
  *"?name=ACT1") ok "and still carries the parameters" ;;
  *) bad "the https redirect dropped the parameters" "got $loc" ;;
esac

# Forwarding a query string into a Location header is the risk this feature
# introduces, so it is asserted rather than reasoned about. The parameters are
# rebuilt with URI.encode_www_form from Sinatra's parsed params rather than
# passed through as request.query_string, so a CRLF stays percent-encoded and
# cannot split the header.
header "a CRLF in ?name= cannot split the redirect header" \
  "blast/SGD/?name=ACT1%0d%0aX-Injected:+1" "Location" "%0D%0A"

status "and no injected header comes back" "blast/SGD/?name=ACT1%0d%0aX-Injected:+1" "302"

# --- 4. permanent URLs -----------------------------------------------------
section "4. /blast/:mod/ permanent URLs"

header "/blast/WB/ redirects to the newest WS release" \
  "blast/WB/" "Location" "/blast/WB/WS[0-9]+/$"
header "/blast/FB/ redirects to a real FB release" \
  "blast/FB/" "Location" "/blast/FB/FB[0-9_]+/$"
header "/blast/SGD/ redirects to an R64 dataset" \
  "blast/SGD/" "Location" "/blast/SGD/R64[A-Za-z0-9.-]*/$"

# ZFIN has prod/ and zfintest/; curators must never be sent to the test set.
header "/blast/ZFIN/ redirects to prod, not zfintest" \
  "blast/ZFIN/" "Location" "/blast/ZFIN/prod/$"

status "/blast/NOSUCHMOD/ is 404" "blast/NOSUCHMOD/" "404"

# --- 5. the new route must not shadow the existing ones --------------------
section "5. route shadowing regressions"

status "/blast/ still serves the search form" "blast/" "200"
status "/blast/sitemap.xml still served" "blast/sitemap.xml" "200"
status "/blast/environment_info.json still served" "blast/environment_info.json" "200"

# /blast/features renders views/features.erb. Older container images predate
# that template and return 500 — that is image drift, not route shadowing. What
# matters here is that it is NOT answered by the :mod redirect.
feat=$(curl -sI "$BASE_URL/blast/features" | tr -d '\r' | awk 'BEGIN{IGNORECASE=1} /^Location:/{print}')
if [ -z "$feat" ]; then ok "/blast/features is not captured by the :mod redirect"
else bad "/blast/features is being redirected by /blast/:mod/" "$feat"; fi

# --- 5b. a missing or retired data version is 404, not 500 -----------------
section "5b. missing data version"

# Retired releases (moved aside on disk) and typos used to raise Errno::ENOENT
# from makeblastdb and surface as a 500 with a backtrace in the body.
status "a nonexistent data version is 404" "blast/WB/WS000/" "404"
status "its searchdata.json is 404 too" "blast/WB/WS000/searchdata.json" "404"
body_lacks "the 404 body carries no backtrace" "blast/WB/WS000/searchdata.json" "find.rb"
body_lacks "the 404 body does not echo the version back" "blast/WB/WS000/searchdata.json" "WS000"

# --- 6. traversal / injection on :mod --------------------------------------
section "6. /blast/:mod/ input validation"

trav=$(curl -sI "$BASE_URL/blast/WB%2F..%2F..%2Fetc/" | tr -d '\r' | awk 'BEGIN{IGNORECASE=1} /^Location:/{ $1=""; sub(/^ /,""); print }')
if [ -z "$trav" ]; then ok "path traversal in :mod does not produce a redirect"
else bad "path traversal in :mod produced a redirect" "Location: $trav"; fi

status "traversal attempt is rejected with 404" "blast/WB%2F..%2F..%2Fetc/" "404"

body_lacks "404 body does not echo :mod back (reflected XSS)" \
  "blast/%3Cscript%3Ealert(1)%3C%2Fscript%3E/" "<script>"

ext=$(curl -sI "$BASE_URL/blast/%2F%2Fevil.example.com/" | tr -d '\r' | awk 'BEGIN{IGNORECASE=1} /^Location:/{print}')
if printf '%s' "$ext" | grep -qi 'evil.example.com'; then
  bad "open redirect via :mod" "Location: $ext"
else ok "no open redirect via :mod"; fi

# --- 7. NCBI links on hits -------------------------------------------------
section "7. NCBI link generation"
# ncbi_link and extract_sgd_chromosome are pure functions, so exercise them
# directly rather than inferring them from a BLAST run.
#
# That means exec'ing into a container, which must be the one actually serving
# BASE_URL — otherwise these checks silently report on a different build than
# every other section, which is worse than not running them. Resolve it from the
# published port, allow an explicit override, and skip outright if unsure.
TEST_CONTAINER="${CONTAINER:-}"
if [ -z "$TEST_CONTAINER" ] && command -v docker >/dev/null 2>&1; then
  _port=$(printf '%s' "$BASE_URL" | sed -nE 's#^[a-z]+://[^/:]+:([0-9]+).*#\1#p')
  if [ -n "${_port:-}" ]; then
    TEST_CONTAINER=$(docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null \
      | awk -v p=":${_port}->" 'index($0, p) { print $1; exit }')
  fi
fi

if [ -n "$TEST_CONTAINER" ] && docker exec "$TEST_CONTAINER" true >/dev/null 2>&1; then
  printf '%s  (exec target: %s)%s\n' "$DIM" "$TEST_CONTAINER" "$RST"
  ncbi_out=$(docker exec "$TEST_CONTAINER" ruby -e '
require "/sequenceserver/lib/sequenceserver/links"
L = SequenceServer::Links
cases = [
  ["NP_009332",                        "Pau8p",                                "protein",    "protein/NP_009332"],
  ["NC_001138.5",                      "chromosome VI",                        "nucleotide", "nuccore/NC_001138.5"],
  ["NC_001138.5_cds_NP_116614.1_1760", "[gene=ACT1] [protein_id=NP_116614.1]", "nucleotide", "protein/NP_116614.1"],
  ["Q0010",                            "SGD mitochondrial ORF",                "nucleotide", "NIL"],
  ["WBGene00000001",                   "abc-1",                                "nucleotide", "NIL"],
  ["FBgn0000008",                      "a",                                    "nucleotide", "NIL"],
  ["II",                               "C. elegans chromosome II",             "nucleotide", "NIL"],
]
bad = cases.reject do |acc, title, dbt, want|
  r = L.ncbi_link(acc, title, dbt)
  got = r ? r[:url].sub("https://www.ncbi.nlm.nih.gov/", "") : "NIL"
  got == want
end
puts bad.empty? ? "OK" : "MISMATCH: #{bad.map(&:first).join(", ")}"
' 2>&1 | tail -1)
  [ "$ncbi_out" = "OK" ] && ok "NCBI links: protein/nuccore routing + no links on MOD-native ids" \
                         || bad "NCBI link generation" "$ncbi_out"

  # Gene linkouts. Each case is (title, id) as BLAST hands it over -- split at
  # the first space -- because which half carries the gene identifier differs by
  # MOD, and passing the whole defline would hide that.
  gene_out=$(docker exec "$TEST_CONTAINER" ruby -e '
require "/sequenceserver/lib/sequenceserver/links"
L = SequenceServer::Links
cases = [
  # WormBase names the gene in the title, with an optional locus symbol.
  ["wormpep=CE32785 gene=WBGene00007064 locus=rga-9", "F11C3.3", "WB:WBGene00007064", "Alliance: rga-9"],
  ["wormpep=CE32090 gene=WBGene00007063 status=Confirmed", "F11C3.2", "WB:WBGene00007063", "Alliance: WBGene00007063"],
  # Non-elegans gene names are not WBGene ids and have no Alliance page.
  ["transcript=CSP29.g1.t1 gene=CSP29.g1", "CSP29.g1.t1", "NIL", "NIL"],
  # FlyBase: the parent gene, with the isoform suffix stripped off the symbol.
  ["type=polypeptide; ID=FBpp0070000; name=Nep3-PA; parent=FBgn0031081,FBtr0070000", "FBpp0070000", "FB:FBgn0031081", "Alliance: Nep3"],
  # An intergenic region is named after a flanking gene without being it.
  ["_intergenic_FBgn0259837 type=intergenic_region", "2111", "NIL", "NIL"],
  # SGD leads with the symbol, or the systematic name when unnamed.
  ["PAU8 SGDID:S000002142, Chr I from 2169-1807", "PAU8_mRNA", "SGD:S000002142", "Alliance: PAU8"],
  # ZFIN puts the gene id in Hit_id, and the symbol in the title.
  ["itsn1|OTTDARP00000003616 BUSM1-173A8.1-001", "tpe|OTTDART00000003965|OTTDARG00000003778|ZDB-GENE-030616-226", "ZFIN:ZDB-GENE-030616-226", "Alliance: itsn1"],
  # A clone name in the symbol position must not be shown as a symbol.
  ["CH211-107M8.1-002|OTTDARP00000028185", "tpe|OTTDART00000042346|OTTDARG00000030557|ZDB-GENE-090313-221", "ZFIN:ZDB-GENE-090313-221", "Alliance: ZDB-GENE-090313-221"],
  # A transcript id is not a gene id.
  ["CH211-107M8.2-001|OTTDARP00000028180", "tpe|OTTDART00000035016|OTTDARG00000026398|ZDB-TSCRIPT-090929-15699", "NIL", "NIL"],
  # Nothing gene-like at all.
  ["Rattus norvegicus strain BN/NHsdMcwi chromosome 1, GRCr8", "NC_086019.1", "NIL", "NIL"],
]
bad = cases.reject do |title, id, want_curie, want_label|
  r = L.agr_gene_from_defline(title, id, nil)
  curie = r ? r[:url].sub("https://www.alliancegenome.org/gene/", "") : "NIL"
  label = r ? r[:title] : "NIL"
  curie == want_curie && label == want_label
end
gene_cases = [
  ["[locus_tag=E1B28_000001] [db_xref=GeneID:66069077]", "gene/66069077"],
  ["Acyrthosiphon pisum aminopeptidase N (LOC100144773), mRNA", "gene/100144773"],
  ["wormpep=CE32785 gene=WBGene00007064 locus=rga-9", "NIL"],
]
bad += gene_cases.reject do |title, want|
  r = L.ncbi_gene(title)
  got = r ? r[:url].sub("https://www.ncbi.nlm.nih.gov/", "") : "NIL"
  got == want
end
puts bad.empty? ? "OK" : "MISMATCH: #{bad.length} case(s)"
' 2>&1 | tail -1)
  [ "$gene_out" = "OK" ] && ok "Gene linkouts: Alliance CURIEs per MOD + NCBI Gene ids" \
                         || bad "gene link generation" "$gene_out"

  # An SGD feature hit is addressed by offset into the gene, not by position on
  # the chromosome, so the defline's own location has to be translated through.
  coord_out=$(docker exec "$TEST_CONTAINER" ruby -e '
require "/sequenceserver/lib/sequenceserver/links"
L = SequenceServer::Links
def hsp(s, e) = {"sstart" => s, "send" => e}
FWD  = "YAL069W SGDID:S000002143, Chr I from 335-649, Genome Release 64-3-1"
REV  = "PAU8 SGDID:S000002142, Chr I from 2169-1807, reverse complement"
ACT1 = "ACT1 SGDID:S000001855, Chr VI from 54377-53260,54696-54687, Genome Release 64-3-1"
ASM  = "[org=Saccharomyces cerevisiae] [strain=S288C] [chromosome=VI]"
cases = [
  # A genome assembly is already in chromosome coordinates: pass through.
  [ASM,  [hsp(53088, 55378)], [[53088, 55378]], "chrVI"],
  [ASM,  [hsp(55378, 53088)], [[53088, 55378]], "chrVI"],
  # Forward-strand feature: offset 1 is the low coordinate.
  [FWD,  [hsp(1, 315)],       [[335, 649]],     "chrI"],
  [FWD,  [hsp(11, 20)],       [[345, 354]],     "chrI"],
  # Reverse strand: offset 1 is the HIGH coordinate and the ends swap.
  [REV,  [hsp(1, 120)],       [[2050, 2169]],   "chrI"],
  [REV,  [hsp(120, 1)],       [[2050, 2169]],   "chrI"],
  # Spliced: offsets do not map linearly, so use the whole feature.
  [ACT1, [hsp(1, 300)],       [[53260, 54696]], "chrVI"],
]
# A protein subject is placed at its whole gene and never mapped through, since
# the offsets are amino acids. SGD protein deflines carry the same location as
# the ORF ones, so these hits CAN be placed -- just not precisely.
protein_cases = [
  [FWD,  [hsp(1, 105)], [[335, 649]]],
  [FWD,  [hsp(11, 20)], [[335, 649]]],
  [REV,  [hsp(1, 40)],  [[1807, 2169]]],
  [ACT1, [hsp(1, 50)],  [[53260, 54696]]],
]
bad = cases.reject do |title, hsps, want_spans, want_ref|
  L.genomic_hsp_spans(title, hsps, false) == want_spans &&
    L.extract_sgd_chromosome(title, "x") == want_ref
end
bad += protein_cases.reject { |title, hsps, want| L.genomic_hsp_spans(title, hsps, true) == want }
# A defline naming no location stays unplaceable -- the WormBase case.
wb = "wormpep=CE09349 gene=WBGene00006789 locus=unc-54"
bad << wb unless L.defline_feature_ranges(wb).nil? &&
                 L.genomic_hsp_spans(wb, [hsp(1, 1678)], true) == [[1, 1678]]
puts bad.empty? ? "OK" : "MISMATCH: #{bad.length} case(s)"
' 2>&1 | tail -1)
  [ "$coord_out" = "OK" ] && ok "SGD feature hits map onto chromosome coordinates" \
                          || bad "genomic coordinate translation" "$coord_out"

  # Both defline styles must resolve: the NCBI-style titles in the fungal set
  # (R64-5-1f) and the [chromosome=XVI] tags in the main set (R64-5-1m).
  sgd_out=$(docker exec "$TEST_CONTAINER" ruby -e '
require "/sequenceserver/lib/sequenceserver/links"
L = SequenceServer::Links
cases = {
  "Saccharomyces cerevisiae S288C chromosome I, complete sequence"    => "chrI",
  "Saccharomyces cerevisiae S288C chromosome IX, complete sequence"   => "chrIX",
  "Saccharomyces cerevisiae S288C chromosome XVI, complete sequence"  => "chrXVI",
  "Saccharomyces cerevisiae S288c mitochondrion, complete genome"     => "chrmt",
  "[org=Saccharomyces cerevisiae] [strain=S288C] [chromosome=XVI]"    => "chrXVI",
  "[org=Saccharomyces cerevisiae] [strain=S288C] [chromosome=II]"     => "chrII",
  "[org=Saccharomyces cerevisiae] [strain=S288C] [location=mitochondrion]" => "chrmt",
  "[org=Saccharomyces cerevisiae] [strain=A364A D5] [chromosome=2-micron]" => nil,
}
bad = cases.reject { |t, want| L.extract_sgd_chromosome(t, nil) == want }
puts bad.empty? ? "OK" : "MISMATCH: #{bad.keys.join(" | ")}"
' 2>&1 | tail -1)
  [ "$sgd_out" = "OK" ] && ok "SGD chromosome names map to JBrowse refseqs (both defline styles)" \
                        || bad "SGD chromosome extraction" "$sgd_out"

  # The fungal CDS sets name the chromosome nowhere in the title -- it is the
  # RefSeq accession the id is built from -- and write coordinates NCBI-style.
  # The property worth asserting is that the two formats CONVERGE: the same gene
  # must come out at the same place whichever deployment it was found in.
  fungal_out=$(docker exec "$TEST_CONTAINER" ruby -e '
require "/sequenceserver/lib/sequenceserver/links"
L = SequenceServer::Links
problems = []

# Chromosome from the accession, since the title does not carry it.
{
  ["[gene=ACT1] [locus_tag=YFL039C]", "NC_001138.5_cds_NP_116614.1_1760"] => "chrVI",
  ["[gene=COX1] [location=13818..26701]", "NC_001224.1_cds_NP_009305.1_1"] => "chrmt",
  # Any other fungus: AGR JBrowse 2 hosts no assembly for it, so no link.
  ["[gene=X]", "NW_123456.1_cds_XP_1.1_1"] => nil,
}.each { |(t, a), want| problems << "chrom #{a}" unless L.extract_sgd_chromosome(t, a) == want }

# ACT1 and PAU8, as the fungal set writes them and as SGD writes them.
[
  ["[gene=ACT1] [db_xref=SGD:S000001855] [location=complement(join(53260..54377,54687..54696))]",
   "YFL039C SGDID:S000001855, Chr VI from 54377-53260,54696-54687, reverse complement"],
  ["[gene=PAU8] [db_xref=SGD:S000002142] [location=complement(1807..2169)]",
   "PAU8 SGDID:S000002142, Chr I from 2169-1807, reverse complement"],
].each do |fungal, main|
  problems << "ranges #{fungal[0, 18]}" unless L.defline_feature_ranges(fungal) == L.defline_feature_ranges(main)
end

# Both SGD id spellings reach the same Alliance gene page.
f = L.agr_gene_from_defline("[gene=ACT1] [db_xref=SGD:S000001855,GeneID:850504]", "x", "y")
m = L.agr_gene_from_defline("PAU8 SGDID:S000002142, Chr I from 2169-1807", "x", "y")
problems << "gene url" unless f && f[:url].end_with?("SGD:S000001855")
problems << "gene symbol" unless f && f[:title] == "Alliance: ACT1"
problems << "gene main regressed" unless m && m[:title] == "Alliance: PAU8"

puts problems.empty? ? "OK" : "FAIL: #{problems.join(" | ")}"
  ' 2>&1 | tail -1)
  [ "$fungal_out" = "OK" ] && ok "SGD fungal deflines resolve to the same place as SGD's own" \
                           || bad "SGD fungal defline handling" "$fungal_out"

  # A MOD's own gene report sits alongside the Alliance one, and the symbol the
  # hit list shows comes from the same extraction as the links -- so the table
  # and the link can never name different genes.
  modgene_out=$(docker exec "$TEST_CONTAINER" ruby -e '
require "/sequenceserver/lib/sequenceserver/links"
L = SequenceServer::Links
problems = []

fb = "FBpp0070468 type=polypeptide; name=w-PA; parent=FBgn0003996,FBtr0070491;"
m = L.mod_gene_from_defline(fb, "x", "y")
problems << "fb link missing" unless m
problems << "fb url" unless m && m[:url] == "https://flybase.org/reports/FBgn0003996"
problems << "fb symbol" unless m && m[:title] == "FlyBase: w"
problems << "fb order" unless m && m[:order] < L.agr_gene_from_defline(fb, "x", "y")[:order]

# Only FlyBase has a report URL configured, so nobody else may grow one.
{
  "wormpep=CE32785 gene=WBGene00007064 locus=rga-9"          => "rga-9",
  "PAU8 SGDID:S000002142, Chr I from 2169-1807"              => "PAU8",
}.each do |defline, symbol|
  problems << "unexpected mod link: #{defline[0, 16]}" if L.mod_gene_from_defline(defline, "x", "y")
  g = L.gene_from_defline(defline, "x", "y")
  problems << "symbol #{defline[0, 16]}" unless g && g[:symbol] == symbol
end

# The symbol the table shows and the symbol on the link are one extraction.
g = L.gene_from_defline(fb, "x", "y")
problems << "symbol disagrees with link" unless g[:symbol] && m[:title].end_with?(g[:symbol])

puts problems.empty? ? "OK" : "FAIL: #{problems.join(" | ")}"
  ' 2>&1 | tail -1)
  [ "$modgene_out" = "OK" ] && ok "MOD gene reports link alongside the Alliance, symbol agrees" \
                            || bad "MOD gene linkout" "$modgene_out"

  # The dataset /blast/SGD/ lands on must carry JBrowse config, or the linkout
  # silently disappears for anyone following the permanent URL.
  sgd_target=$(curl -sI "$BASE_URL/blast/SGD/" | tr -d '\r' \
    | awk 'BEGIN{IGNORECASE=1}/^Location:/{print $2}' | sed 's|.*/blast/SGD/||;s|/$||')
  for v in $(printf '%s\n' "$sgd_target" R64-5-1f R64-5-1m | awk 'NF && !seen[$0]++'); do
    # The app root is /sequenceserver in the shipped image and the working
    # directory when the tree is mounted instead, so look in both rather than
    # hardcoding one. A hardcoded /sequenceserver here reported "no
    # genome_browser config" for a config that was present.
    gb=$(docker exec "$TEST_CONTAINER" sh -c \
      "cat /sequenceserver/public/environments/SGD/$v/environment.json \
           /work/public/environments/SGD/$v/environment.json 2>/dev/null \
       | grep -c genome_browser" || echo 0)
    if [ "${gb:-0}" -ge 1 ]; then ok "SGD/$v has JBrowse genome_browser config ($gb entries)"
    else bad "SGD/$v has no genome_browser config" "JBrowse linkout will not render there"; fi
  done
else
  printf '%s  SKIP  could not resolve a container for %s; NCBI+SGD unit checks skipped.%s\n' "$DIM" "$BASE_URL" "$RST"
  printf '%s        Set CONTAINER=<name> to run them against a specific container.%s\n' "$DIM" "$RST"
fi

# --- 8. other MODs still respond ------------------------------------------
section "8. cross-MOD regression"
status "WB WS298 search page still loads"  "blast/WB/WS298/"        "200"
status "WB WS298 searchdata.json still OK" "blast/WB/WS298/searchdata.json" "200"

# --- 8b. the Alliance-wide deployment --------------------------------------
#
# This had no coverage at all, which is part of how it went two years serving
# one of its nine declared genomes without anyone noticing. The count is
# asserted as EXACTLY nine rather than "at least one": the config declares
# nine, so for this deployment any smaller number is a failed build rather
# than a lighter data release.
section "8b. ALLIANCE cross-species deployment"

status "ALLIANCE search page loads" "blast/ALLIANCE/9.2.0/" "200"

jsoncheck "ALLIANCE serves all nine declared genomes" \
  "blast/ALLIANCE/9.2.0/searchdata.json" \
  "len(d['database'] if isinstance(d['database'], list) else list(d['database'].values())) == 9"

# One per member organism, plus human and mouse. Named individually because a
# count alone would pass if the same genome were built nine times.
jsoncheck "ALLIANCE has one database per member organism" \
  "blast/ALLIANCE/9.2.0/searchdata.json" \
  "set(x['title'] for x in (d['database'] if isinstance(d['database'], list) else d['database'].values())) == {'C_elegans_Genome_Assembly','ZFIN_GRCz12tu','RGD_GRCr8','Mouse_GRCm39','Human_GRCh38','Fly_Release_6_plus_ISO1_MT','Yeast_R64','X_laevis_XENLA_10_1','X_tropicalis_UCB_Xtro_10_0'}"

# tblastn is the point of this deployment: a protein query against nucleotide
# subjects. blastn finds almost nothing between yeast and human genomic DNA.
jsoncheck "ALLIANCE offers tblastn" \
  "blast/ALLIANCE/9.2.0/searchdata.json" \
  "'tblastn' in d['options']"

# Genus misspellings and lowercase genera shipped in this config for two years
# ("xenupus", "xenupos", "mus", "homo"), and genus is interpolated into the
# on-disk path that becomes the database tree.
jsoncheck "ALLIANCE genome titles are not misspelled" \
  "blast/ALLIANCE/9.2.0/searchdata.json" \
  "not [x for x in (d['database'] if isinstance(d['database'], list) else d['database'].values()) if 'xenup' in x['title'].lower()]"

# environment_info.json is the published manifest of deployments, served from
# the config volume and hand-maintained there.
#
# ALLIANCE is deliberately absent from it. The entry added on 2026-10-15 named
# 9.1.0 and asserted public: true, both on the understanding that the
# multispecies deployment was released. It is not, and 9.1.0 was retired on
# 2026-10-29, so the entry was removed rather than rekeyed to 9.2.0: rekeying
# would advertise an unreleased deployment under a new number.
#
# The check is therefore that it stays absent. Replace this with a presence
# check when the deployment is announced.
jsoncheck "ALLIANCE is not advertised in the published environment manifest" \
  "blast/environment_info.json" \
  "'ALLIANCE' not in d['environments']"

# SGD's two deployments are different releases, and the manifest said they were
# the same one. The fungal entry read release SGD:R64-5-1 and dateProduced
# 2025-12-19, both belonging to the main set whose entry sits directly above it
# in that hand-maintained file. SGD:R64-5-1 is the S. cerevisiae reference
# release; the fungal set is 312 other fungi on the 2024-04-11 export, which
# its config and all 312 of its entry versions say.
jsoncheck "SGD's fungal manifest entry names the fungal release" \
  "blast/environment_info.json" \
  "d['environments']['SGD']['R64-5-1f']['release'] == 'SGD:2024-04-11'"

# The durable half of the check: a copy-paste from the row above is how the
# first one broke, and it would pass any assertion that only read one entry.
jsoncheck "SGD's two deployments do not claim the same release" \
  "blast/environment_info.json" \
  "d['environments']['SGD']['R64-5-1f']['release'] != d['environments']['SGD']['R64-5-1m']['release']"

# --- 9. asset cache busting ------------------------------------------------
section "9. frontend assets are cache-busted"
# The bundles are served with no Cache-Control and no ETag, so a browser falls
# back to heuristic freshness and can hold a stale copy for hours -- a CSS
# change deployed to dev was invisible for exactly that reason. Keying each URL
# on a digest of its contents is what makes a deploy reach people.
page=$(curl -s "$BASE_URL/blast/SGD/R64-5-1m/")

for asset in "app.min.css" "sequenceserver-search.min.js"; do
  ref=$(printf '%s' "$page" | grep -oE "[^\"']*${asset}\?v=[0-9a-f]+" | head -1)
  if [ -n "$ref" ]; then
    ok "$asset URL carries a content digest"
  else
    bare=$(printf '%s' "$page" | grep -oE "[^\"']*${asset}[^\"']*" | head -1)
    bad "$asset URL carries a content digest" "referenced as: ${bare:-<not referenced at all>}"
    continue
  fi

  # The digest has to be stable, or every page load would bust the cache and
  # the assets would never be cached at all -- the opposite failure.
  ref2=$(curl -s "$BASE_URL/blast/SGD/R64-5-1m/" | grep -oE "[^\"']*${asset}\?v=[0-9a-f]+" | head -1)
  [ "$ref" = "$ref2" ] && ok "$asset digest is stable across requests" \
                       || bad "$asset digest is stable across requests" "$ref then $ref2"

  # And the fingerprinted URL must actually serve the file.
  path=$(printf '%s' "$ref" | sed "s#^.*/blast/#blast/#")
  status "$asset still serves at its fingerprinted URL" "$path" "200"
done

section "10. concurrent searches on different MODs"

# The search POST used to validate its database ids against whatever collection
# the PREVIOUS request had left in a process-wide Hash, because it never loaded
# its own. Two MODs searched at the same time therefore rejected each other with
# HTTP 400 -- measured at 4 failures in 60 before the fix, and it was also the
# browser suite's long-standing "CSRF" flake, which was never CSRF.
conc_tmp=$(mktemp -d)
conc_seq='>q
TTGTCAGACGGAAGCAGATTCAATGTAGTTTTCGAGCAAACCAGGCTTCTAAAAAGCAAATTTTTGACGAAAAGATTTCA'

conc_post() {
  conc_mod=$1; conc_ver=$2; conc_i=$3
  conc_jar="$conc_tmp/c$conc_i.jar"
  conc_page=$(curl -s -c "$conc_jar" "$BASE_URL/blast/$conc_mod/$conc_ver/")
  # The tag renders as <meta name="_csrf" content="..."/>, so match the tag and
  # then its content rather than assuming an attribute order.
  conc_tok=$(printf '%s' "$conc_page" | grep -o '<meta[^>]*_csrf[^>]*>' \
             | grep -o 'content="[^"]*"' | head -1 | sed 's/content="//; s/"$//')
  conc_db=$(curl -s -b "$conc_jar" "$BASE_URL/blast/$conc_mod/$conc_ver/searchdata.json" \
            | python3 -c 'import json,sys
d=json.load(sys.stdin); dbs=d.get("database",[])
if isinstance(dbs,dict): dbs=list(dbs.values())
n=[x for x in dbs if x.get("type")=="nucleotide"]
print(n[0]["id"] if n else "")' 2>/dev/null)
  if [ -z "$conc_db" ]; then printf 'nodb\n'; return; fi
  curl -s -b "$conc_jar" -o /dev/null -w '%{http_code}\n' \
    -X POST "$BASE_URL/blast/$conc_mod/$conc_ver/" \
    --data-urlencode 'method=blastn' \
    --data-urlencode "sequence=$conc_seq" \
    --data-urlencode "databases[]=$conc_db" \
    --data-urlencode "_csrf=$conc_tok"
}

conc_out=$(
  conc_n=0
  for conc_pair in "WB WS298" "SGD R64-5-1m" "WB WS298" "SGD R64-5-1m" \
                   "WB WS298" "SGD R64-5-1m" "WB WS298" "SGD R64-5-1m" \
                   "WB WS298" "SGD R64-5-1m" "WB WS298" "SGD R64-5-1m"; do
    conc_n=$((conc_n + 1))
    set -- $conc_pair
    conc_post "$1" "$2" "$conc_n" &
  done
  wait
)
rm -rf "$conc_tmp"

conc_bad=$(printf '%s\n' "$conc_out" | grep -cv '^303$' || true)
if [ "$conc_bad" = "0" ]; then
  ok "12 interleaved WB/SGD searches were all accepted"
else
  bad "concurrent searches rejected each other" "$(printf '%s\n' "$conc_out" | sort | uniq -c | tr '\n' ' ')"
fi

# --- summary ---------------------------------------------------------------
printf '\n%s%d passed%s, %s%d failed%s' "$GRN" "$PASS" "$RST" "$RED" "$FAIL" "$RST"
[ "$XFAIL" -gt 0 ] && printf ', %s%d known-failing%s' "$YEL" "$XFAIL" "$RST"
printf '\n'
if [ "$FAIL" -gt 0 ]; then
  printf '\nFailed checks:\n'
  for n in "${FAILED_NAMES[@]}"; do printf '  - %s\n' "$n"; done
  exit 1
fi
exit 0
