#!/usr/bin/env bash
# Live two-app smoke test of the Link v1 rapport <-> cairn profile.
#
#   CAIRN_DIR=../cairn RAPPORT_DIR=../rapport bash scripts/e2e-rapport-cairn.sh
#
# Boots a real Cairn and a real Rapport from the given checkouts on two free
# 127.0.0.1 ports, each with its own disposable data folder, SQLite
# databases, SECRET_KEY_BASE and background jobs, then drives the whole
# profile through each app's own UI routes and checks every Link v1 document
# on the wire against schemas/:
#
#   discovery (zero PII) -> pairing with a one-use ldpair_ code (allow_private
#   for loopback) -> GET /connection on both -> a won deal starts a Cairn
#   project (idempotent replay) -> previews both ways, client role hidden ->
#   a completed to-do list pushed as a signed event and written on the deal's
#   timeline -> pause (423) and resume on each side -> disconnect, revoked on
#   both sides.
#
# Not part of scripts/accept.sh: it needs both app checkouts with their gems
# installed (Ruby, Bundler, SQLite), plus curl and python3. Nothing is
# written outside a temporary folder except each app's own log/ and tmp/.
# E2E_KEEP=1 keeps the temporary folder for a look afterwards.
#
# How each app runs: Cairn as its own scripts/accept.sh runs it (RAILS_ENV=test,
# CAIRN_TEST_JOBS=async so jobs run in the server). Rapport's test
# environment uses Rails' :test job adapter, which never runs a job, and has
# no switch for it, so Rapport runs in RAILS_ENV=development (async jobs,
# CSRF on: the script sends each form's token like a browser).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CAIRN_DIR="$(cd "${CAIRN_DIR:-$ROOT/../cairn}" 2>/dev/null && pwd)" || { echo "e2e: CAIRN_DIR (${CAIRN_DIR:-$ROOT/../cairn}) not found" >&2; exit 2; }
RAPPORT_DIR="$(cd "${RAPPORT_DIR:-$ROOT/../rapport}" 2>/dev/null && pwd)" || { echo "e2e: RAPPORT_DIR (${RAPPORT_DIR:-$ROOT/../rapport}) not found" >&2; exit 2; }
for dir in "$CAIRN_DIR" "$RAPPORT_DIR"; do
  [ -x "$dir/bin/rails" ] || { echo "e2e: $dir is not a Rails app checkout" >&2; exit 2; }
done
for tool in ruby curl python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "e2e: needs $tool" >&2; exit 2; }
done

# ------------------------------------------------------------ scratch space

tmp_base="${TMPDIR:-/tmp}"
# Long TMPDIRs (macOS) break UNIX socket paths some gems make; keep it short.
[ "${#tmp_base}" -gt 60 ] && [ -d /tmp ] && tmp_base=/tmp
scratch="$(mktemp -d "${tmp_base%/}/link-e2e.XXXXXX")"
mkdir -p "$scratch/tmp" "$scratch/cairn-data" "$scratch/rapport-data" "$scratch/wire"
export TMPDIR="$scratch/tmp"

cairn_pid="" rapport_pid=""
stop() { # pid, pidfile
  pids="$1"
  if [ -f "$2" ]; then pids="$pids $(cat "$2" 2>/dev/null || true)"; fi
  for p in $pids; do kill "$p" 2>/dev/null || true; done
  for p in $pids; do
    w=0
    while [ "$w" -lt 25 ] && kill -0 "$p" 2>/dev/null; do sleep 0.2; w=$((w + 1)); done
    kill -9 "$p" 2>/dev/null || true
  done
  for p in $pids; do wait "$p" 2>/dev/null || true; done
}
cleanup() {
  status=$?
  stop "$cairn_pid" "$scratch/cairn.pid"
  stop "$rapport_pid" "$scratch/rapport.pid"
  if [ "${E2E_KEEP:-}" = "1" ]; then
    echo "e2e: kept $scratch"
  else
    rm -rf "$scratch"
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() {
  echo "e2e: FAIL: $*" >&2
  for app in cairn rapport; do
    if [ -s "$scratch/$app.log" ]; then
      echo "---- last lines of the $app server log" >&2
      tail -n 40 "$scratch/$app.log" >&2
    fi
  done
  exit 1
}
step() { printf '\n== %s\n' "$*"; }
ok() { printf '  ok  %s\n' "$*"; }
contains() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }

# --------------------------------------------------- schema checker (python)

# The same jsonschema provisioning as scripts/accept.sh.
if python3 - <<'PY' 2>/dev/null
import sys
from importlib import metadata
import referencing  # noqa: F401
major, minor = (int(x) for x in metadata.version("jsonschema").split(".")[:2])
sys.exit(0 if (major, minor) >= (4, 18) else 1)
PY
then
  PYRUN="python3"
elif command -v uv >/dev/null 2>&1; then
  PYRUN="uv run --quiet --no-project --with-requirements $ROOT/scripts/requirements.txt python"
else
  if [ ! -x "$ROOT/.venv-accept/bin/python" ]; then
    python3 -m venv "$ROOT/.venv-accept"
    "$ROOT/.venv-accept/bin/python" -m pip install --quiet --disable-pip-version-check -r "$ROOT/scripts/requirements.txt"
  fi
  PYRUN="$ROOT/.venv-accept/bin/python"
fi

# schema_ok <file> <schema>...: the captured document passes every schema.
schema_ok() {
  file="$1"; shift
  # shellcheck disable=SC2086
  out="$($PYRUN "$ROOT/scripts/e2e_check.py" "$@" "$file" 2>&1)" || fail "$(basename "$file") is not valid $*:
$out
$(head -c 2000 "$file")"
}

# jget <file> <python expression over d>: prints a value from a JSON file.
jget() {
  python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
v = eval(sys.argv[2], {"d": d})
print("null" if v is None else str(v).lower() if isinstance(v, bool) else v)
' "$1" "$2"
}

# ------------------------------------------------------------- the two apps

free_port() { ruby -rsocket -e 's = TCPServer.new("127.0.0.1", 0); puts s.addr[1]; s.close'; }
cairn_port="$(free_port)"
rapport_port="$(free_port)"
while [ "$rapport_port" = "$cairn_port" ]; do rapport_port="$(free_port)"; done
C="http://127.0.0.1:$cairn_port"
R="http://127.0.0.1:$rapport_port"
cairn_secret="$(ruby -rsecurerandom -e 'print SecureRandom.hex(64)')"
rapport_secret="$(ruby -rsecurerandom -e 'print SecureRandom.hex(64)')"

# Each app gets only its own settings: nothing shared but the loopback interface.
cairn() {
  (cd "$CAIRN_DIR" && env -u RAPPORT_DATA -u RAPPORT_URL RAILS_ENV=test CAIRN_DATA="$scratch/cairn-data" CAIRN_URL="$C" \
    CAIRN_TEST_JOBS=async SECRET_KEY_BASE="$cairn_secret" "$@")
}
rapport() {
  (cd "$RAPPORT_DIR" && env -u CAIRN_DATA -u CAIRN_URL RAILS_ENV=development RAPPORT_DATA="$scratch/rapport-data" RAPPORT_URL="$R" \
    RAPPORT_TIME_ZONE=UTC SECRET_KEY_BASE="$rapport_secret" "$@")
}
cairn_ruby() { cairn bin/rails runner "$1" 2>/dev/null; }
rapport_ruby() { rapport bin/rails runner "$1" 2>/dev/null; }

step "prepare both apps ($CAIRN_DIR at $(git -C "$CAIRN_DIR" rev-parse --short HEAD 2>/dev/null || echo '?'), $RAPPORT_DIR at $(git -C "$RAPPORT_DIR" rev-parse --short HEAD 2>/dev/null || echo '?'))"
# A clean clone has no gems yet (when bundle is on PATH; bin/rails needs them either way).
if command -v bundle >/dev/null 2>&1; then
  (cd "$CAIRN_DIR" && { bundle check >/dev/null 2>&1 || bundle install; })
  (cd "$RAPPORT_DIR" && { bundle check >/dev/null 2>&1 || bundle install; })
fi
cairn bin/rails db:prepare >/dev/null 2>&1 || fail "cairn db:prepare failed"
rapport bin/rails db:prepare >/dev/null 2>&1 || fail "rapport db:prepare failed"
printf 'cairn-owner-pass\n' | cairn bin/cairn user add --name "Cairn Owner" --email owner@example.com >/dev/null 2>&1 \
  || fail "bin/cairn user add (owner) failed"
printf 'cairn-client-pass\n' | cairn bin/cairn user add --name "Casey Client" --email client@example.com >/dev/null 2>&1 \
  || fail "bin/cairn user add (client) failed"
printf 'rapport-owner-pass\n' | rapport bin/rapport user add --name "Rapport Owner" --email owner@example.com --role owner >/dev/null 2>&1 \
  || fail "bin/rapport user add failed"
ok "fresh SQLite databases under $scratch; owners seeded in both apps"

start() { # app, port, pidfile, log
  "$1" bin/rails server -b 127.0.0.1 -p "$2" -P "$3" >"$4" 2>&1 &
}
start cairn "$cairn_port" "$scratch/cairn.pid" "$scratch/cairn.log"
cairn_pid=$!
start rapport "$rapport_port" "$scratch/rapport.pid" "$scratch/rapport.log"
rapport_pid=$!
wait_up() { # base, pid, name
  tries=0
  until curl -fsS -o /dev/null "$1/up" 2>/dev/null; do
    tries=$((tries + 1))
    [ "$tries" -lt 120 ] || fail "$3 did not start on $1"
    kill -0 "$2" 2>/dev/null || fail "$3 exited while starting"
    sleep 0.5
  done
}
wait_up "$C" "$cairn_pid" cairn
wait_up "$R" "$rapport_pid" rapport
ok "cairn on $C, rapport on $R"

# ----------------------------------------------------------- HTTP helpers

W="$scratch/wire"
# api <out-file> <method> <url> [token] [json-body]: prints the status.
api() {
  set -- "$@" "" ""
  curl -sS -o "$1" -w '%{http_code}' -X "$2" -H 'Accept: application/json' \
    ${4:+-H "Authorization: Bearer $4"} ${5:+-H 'Content-Type: application/json' --data-binary "$5"} "$3"
}

# Cairn's test environment needs no CSRF token.
cairn_jar_owner="$scratch/cairn-owner.jar"
cairn_jar_client="$scratch/cairn-client.jar"
cairn_form() { # jar, method, path, curl args...; prints "status location"
  jar="$1" method="$2" path="$3"; shift 3
  curl -sS -b "$jar" -c "$jar" -o /dev/null -w '%{http_code} %{redirect_url}' -X "$method" "$@" "$C$path"
}
cairn_get() { curl -sS -b "$1" -c "$1" "$C$2"; }

# Rapport runs in development: forms carry the session's CSRF token.
rapport_jar="$scratch/rapport-owner.jar"
rapport_csrf() {
  curl -sS -b "$rapport_jar" -c "$rapport_jar" "$R${1:-/settings/connected_apps}" \
    | sed -n 's/.*<meta name="csrf-token" content="\([^"]*\)".*/\1/p' | head -n 1
}
rapport_form() { # method, path, curl args...; prints "status location"
  method="$1" path="$2"; shift 2
  token="$(rapport_csrf)"
  [ -n "$token" ] || fail "rapport served no CSRF token"
  curl -sS -b "$rapport_jar" -c "$rapport_jar" -o /dev/null -w '%{http_code} %{redirect_url}' -X "$method" \
    -H "X-CSRF-Token: $token" "$@" "$R$path"
}
rapport_get() { curl -sS -b "$rapport_jar" -c "$rapport_jar" "$R$1"; }

# --------------------------------------------------------------- discovery

step "discovery: GET /.well-known/lipford-dutch.json on both apps"
for pair in "cairn $C" "rapport $R"; do
  app="${pair%% *}" base="${pair#* }"
  got="$(api "$W/discovery-$app.json" GET "$base/.well-known/lipford-dutch.json")"
  [ "$got" = "200" ] || fail "$app discovery gave $got"
  schema_ok "$W/discovery-$app.json" discovery
  [ "$(jget "$W/discovery-$app.json" 'd["app"]')" = "$app" ] || fail "$app discovery names app $(jget "$W/discovery-$app.json" 'd["app"]')"
  ok "$app: valid discovery.schema.json ($(tr -d '\n' < "$W/discovery-$app.json" | head -c 160))"
done

# ----------------------------------------------------------------- sign-in

step "owners sign in"
got="$(cairn_form "$cairn_jar_owner" POST /session --data-urlencode email_address=owner@example.com --data-urlencode password=cairn-owner-pass)"
[ "${got%% *}" = "302" ] || fail "cairn owner sign-in gave '$got'"
signin_token="$(curl -sS -b "$rapport_jar" -c "$rapport_jar" "$R/session/new" | sed -n 's/.*name="authenticity_token" value="\([^"]*\)".*/\1/p' | head -n 1)"
got="$(curl -sS -b "$rapport_jar" -c "$rapport_jar" -o /dev/null -w '%{http_code}' --data-urlencode "authenticity_token=$signin_token" \
  --data-urlencode email_address=owner@example.com --data-urlencode password=rapport-owner-pass "$R/session")"
[ "$got" = "302" ] || fail "rapport owner sign-in gave $got"
got="$(curl -sS -b "$rapport_jar" -o /dev/null -w '%{http_code}' "$R/settings/connected_apps")"
[ "$got" = "200" ] || fail "rapport owner cannot open Connected apps ($got)"
ok "both owners signed in; Connected apps opens on both"

# ----------------------------------------------------------------- pairing

step "pairing: Cairn (issuer) mints ldpair_, Rapport (initiator) connects with allow_private"
got="$(cairn_form "$cairn_jar_owner" POST /admin/connected_apps/pairing_code \
  -d 'scopes[]=previews:read' -d 'scopes[]=events:read' -d 'scopes[]=events:write' -d 'scopes[]=projects:write' -d allow_private=1)"
[ "${got%% *}" = "303" ] || fail "minting a Cairn pairing code gave '$got'"
code="$(cairn_get "$cairn_jar_owner" /admin/connected_apps | grep -oE 'ldpair_[1-9A-HJ-NP-Za-km-z]{16,32}' | head -n 1 || true)"
[ -n "$code" ] || fail "Cairn's Connected apps page shows no ldpair_ code after minting"
ok "Cairn minted a one-use code (${code:0:10}…)"

got="$(rapport_form POST /settings/connected_apps/connect --data-urlencode "origin=$C" --data-urlencode "code=$code" \
  -d 'scopes[]=previews:read' -d 'scopes[]=events:read' -d 'scopes[]=events:write' -d receives_push=1 -d allow_private=1)"
[ "${got%% *}" = "303" ] || fail "Rapport connect gave '$got'"
page="$(rapport_get /settings/connected_apps)"
contains "$page" "Connected to" || fail "Rapport did not say it connected: $(printf '%s' "$page" | grep -oE 'class="flash[^>]*>[^<]*' | head -n 3)"
ok "Rapport says it connected to Cairn"

# The same code a second time: the issuer must refuse it (one use).
got="$(rapport_form POST /settings/connected_apps/connect --data-urlencode "origin=$C" --data-urlencode "code=$code" \
  -d 'scopes[]=previews:read' -d receives_push=1 -d allow_private=1)"
page="$(rapport_get /settings/connected_apps)"
contains "$page" "Connected to Cairn" && fail "a spent pairing code connected a second time"

# The harness acts as each peer with the credentials that peer holds, read
# from that app's own encrypted store.
state_rapport="$(rapport_ruby 'c = LinkConnection.order(:id).last; puts [ c.id, c.status, c.outbound_token, c.inbound_signing_secret, LinkConnection.count, c.last_error.to_s.tr("\n", " ") ].join("|")')"
IFS='|' read -r r_conn_id r_status r_to_c_token r_inbound_secret r_count r_error <<EOF
$state_rapport
EOF
state_cairn="$(cairn_ruby 'c = Link::Connection.order(:id).last; puts [ c.id, c.status, c.outgoing_token, Link::Connection.count, c.allow_private, c.peer_receives_push, c.last_error.to_s.tr("\n", " ") ].join("|")')"
IFS='|' read -r c_conn_id c_status c_to_r_token c_count c_allow_private c_peer_push c_error <<EOF
$state_cairn
EOF
[ "$r_count" = "1" ] && [ "$c_count" = "1" ] || fail "expected one connection on each side, got rapport=$r_count cairn=$c_count"
[ "$r_status" = "active" ] && [ "$c_status" = "active" ] || fail "connection not active on both sides: rapport=$r_status cairn=$c_status"
[ -z "$r_error" ] || fail "Rapport recorded a problem confirming the connection: $r_error"
[ -z "$c_error" ] || fail "Cairn recorded a problem on the connection: $c_error"
[ "$c_allow_private" = "true" ] && [ "$c_peer_push" = "true" ] || fail "Cairn's connection: allow_private=$c_allow_private peer_receives_push=$c_peer_push"
case "$r_to_c_token$c_to_r_token" in ldlink_*ldlink_*) ;; *) fail "the connection tokens are not ldlink_ tokens" ;; esac
ok "one active connection on each side (rapport #$r_conn_id, cairn #$c_conn_id); the code worked once"

for pair in "cairn $C $r_to_c_token" "rapport $R $c_to_r_token"; do
  set -- $pair
  got="$(api "$W/connection-$1.json" GET "$2/api/link/v1/connection" "$3")"
  [ "$got" = "200" ] || fail "GET $1 /api/link/v1/connection gave $got: $(cat "$W/connection-$1.json")"
  schema_ok "$W/connection-$1.json" connection
  [ "$(jget "$W/connection-$1.json" 'd["status"]')" = "active" ] || fail "$1 reports the connection as $(jget "$W/connection-$1.json" 'd["status"]')"
  [ "$(jget "$W/connection-$1.json" 'd["local"]["app"]')" = "$1" ] || fail "$1's connection document names another local app"
  ok "$1: GET /api/link/v1/connection is valid connection.schema.json, active"
done
[ "$(jget "$W/connection-cairn.json" 'sorted(d["scopes"]["granted_to_peer"])')" = "['events:read', 'events:write', 'previews:read', 'projects:write']" ] \
  || fail "Cairn granted Rapport $(jget "$W/connection-cairn.json" 'd["scopes"]["granted_to_peer"]')"
[ "$(jget "$W/connection-rapport.json" 'sorted(d["scopes"]["granted_to_peer"])')" = "['events:read', 'events:write', 'previews:read']" ] \
  || fail "Rapport granted Cairn $(jget "$W/connection-rapport.json" 'd["scopes"]["granted_to_peer"]')"
[ "$(jget "$W/connection-cairn.json" 'd["peer"]["instance_id"]')" = "$(jget "$W/discovery-rapport.json" 'd.get("instance_id")')" ] \
  || fail "Cairn's peer instance_id is not Rapport's discovery instance_id"
ok "scopes match the profile (SPEC §11.1) and instance ids match discovery"

# ------------------------------------------------------- a won Rapport deal

step "Rapport: contact, company and deal through the UI; the deal is won"
got="$(rapport_form POST /companies --data-urlencode 'company[name]=Acme Rebuild Co')"
case "$got" in "302 $R/companies/"*) ;; *) fail "creating a company gave '$got'" ;; esac
company_id="${got##*/}"
got="$(rapport_form POST /contacts --data-urlencode 'contact[first_name]=Avery' --data-urlencode 'contact[last_name]=Stone' \
  --data-urlencode 'contact[email]=avery.stone@example.com' --data-urlencode "contact[company_id]=$company_id")"
case "$got" in "302 $R/contacts/"*) ;; *) fail "creating a contact gave '$got'" ;; esac
contact_id="${got##*/}"
stage_id="$(rapport_get /deals/new | python3 -c '
import re, sys
html = sys.stdin.read()
select = re.search(r"<select[^>]*name=\"deal\[stage_id\]\"[^>]*>(.*?)</select>", html, re.S)
option = select and re.search(r"<option[^>]*value=\"(\d+)\"", select.group(1))
print(option.group(1) if option else "")')"
[ -n "$stage_id" ] || fail "the new deal form offers no stage"
got="$(rapport_form POST /deals --data-urlencode 'deal[name]=Website rebuild' --data-urlencode "deal[contact_id]=$contact_id" \
  --data-urlencode "deal[company_id]=$company_id" --data-urlencode 'deal[value]=48250' --data-urlencode "deal[stage_id]=$stage_id")"
case "$got" in "302 $R/deals/"*) ;; *) fail "creating a deal gave '$got'" ;; esac
deal_id="${got##*/}"
deal_url="$R/deals/$deal_id"
frame="$(rapport_get "/deals/$deal_id/links")"
contains "$frame" "cairn_projects/new" && fail "an open deal offers Start Cairn project"
got="$(rapport_form PATCH "/deals/$deal_id/win")"
[ "${got%% *}" = "303" ] || fail "winning the deal gave '$got'"
ok "deal #$deal_id (company #$company_id, contact #$contact_id) is won"

# ------------------------------------------------------ Start Cairn project

step "Rapport: Start Cairn project on the won deal"
frame="$(rapport_get "/deals/$deal_id/links")"
contains "$frame" "Start Cairn project" || fail "the won deal's Connected apps panel has no Start Cairn project button"
start_path="$(printf '%s\n' "$frame" | grep -oE "/deals/$deal_id/cairn_projects/new\?connection_id=[0-9]+" | head -n 1 || true)"
[ -n "$start_path" ] || fail "no Start Cairn project link with a connection id"
got="$(curl -sS -b "$rapport_jar" -o /dev/null -w '%{http_code}' "$R$start_path")"
[ "$got" = "200" ] || fail "the Start Cairn project form gave $got"
start_project() {
  rapport_form POST "/deals/$deal_id/cairn_projects" -d "connection_id=$r_conn_id" --data-urlencode 'name=Website rebuild' \
    -d 'template_id=' --data-urlencode 'member_emails[]=owner@example.com' --data-urlencode 'member_emails[]=nobody-here@example.com'
}
got="$(start_project)"
[ "$got" = "303 $deal_url" ] || fail "Start Cairn project gave '$got'"
page="$(rapport_get "/deals/$deal_id")"
contains "$page" "Started the Cairn project" || fail "Rapport did not say it started the project: $(printf '%s' "$page" | grep -oE 'Cairn[^<]{0,120}' | head -n 3)"
contains "$page" "nobody-here@example.com" || fail "Rapport did not report the email Cairn skipped"

project_state() {
  cairn_ruby "
    links = Link::ExternalLink.where(remote_app: 'rapport', remote_type: 'deal', remote_id: '$deal_id')
    l = links.first
    puts [ Project.where(name: 'Website rebuild').count, links.count, l&.project_id, l&.visible_to_clients, l&.remote_url,
      l && l.project.memberships.joins(:member).pluck('members.email_address').sort.join(','),
      Link::IdempotencyKey.count ].join('|')"
}
IFS='|' read -r projects links project_id visible remote_url members idem <<EOF
$(project_state)
EOF
[ "$projects" = "1" ] && [ "$links" = "1" ] || fail "Cairn has $projects 'Website rebuild' projects and $links links to deal $deal_id"
[ "$visible" = "false" ] || fail "Cairn stored the deal link with visible_to_clients=$visible"
[ "$remote_url" = "$deal_url" ] || fail "Cairn's link points at $remote_url, not $deal_url"
contains "$members" "owner@example.com" || fail "Cairn did not add the matching active person (members: $members)"
contains "$members" "nobody-here" && fail "Cairn added an email with no account"
project_url="$C/projects/$project_id"
ok "Cairn project #$project_id has the deal as a team-only link (visible_to_clients: false)"

got="$(start_project)"
[ "$got" = "303 $deal_url" ] || fail "repeating Start Cairn project gave '$got'"
IFS='|' read -r projects2 links2 project_id2 _ _ _ idem2 <<EOF
$(project_state)
EOF
[ "$projects2" = "1" ] && [ "$links2" = "1" ] && [ "$project_id2" = "$project_id" ] \
  || fail "repeating the start made a duplicate: $projects2 projects, $links2 links"
[ "$idem2" = "$idem" ] || fail "the replay stored another Idempotency-Key ($idem then $idem2)"
r_links="$(rapport_ruby "puts LinkedRecord.where(subject_type: 'Deal', subject_id: $deal_id).count")"
[ "$r_links" = "1" ] || fail "Rapport has $r_links links on the deal after the replay"
ok "repeating the won-deal start is idempotent (one project, one link on each side)"

# Cairn tells Rapport with project.created; Rapport writes it on the timeline.
wait_for_page() { # path, text, what
  tries=0
  until contains "$(rapport_get "$1")" "$2"; do
    tries=$((tries + 1))
    [ "$tries" -lt 60 ] || fail "$3"
    sleep 0.5
  done
}
wait_for_page "/deals/$deal_id" "Project &#39;Website rebuild&#39; started" "Rapport's deal timeline never showed Cairn's project.created"
ok "project.created reached the deal's timeline"

# ----------------------------------------------------------------- previews

step "previews: Rapport's delivery card reads Cairn live, Cairn's chip reads Rapport live"
# A live fetch is the only thing that sets a link's preview_fetched_at.
rapport_fetched() { rapport_ruby "print LinkedRecord.find_by!(subject_type: 'Deal', subject_id: $deal_id).preview_fetched_at.to_f"; }
cairn_fetched() { cairn_ruby "print Link::ExternalLink.find_by!(project_id: $project_id, remote_type: 'deal').preview_fetched_at.to_f"; }
before="$(rapport_fetched)"
frame="$(rapport_get "/deals/$deal_id/links")"
after="$(rapport_fetched)"
[ "$before" = "0.0" ] && [ "$after" != "0.0" ] || fail "loading the deal's panel did not fetch Cairn's preview live (fetched_at $before then $after)"
contains "$frame" "Website rebuild" || fail "the deal's panel does not show the linked project"
contains "$frame" "as of" || fail "the deal's panel shows no live preview: $(printf '%s' "$frame" | grep -oE 'linked-record__meta">[^<]*' | head -n 3)"
contains "$frame" "Start Cairn project" && fail "the deal still offers Start Cairn project once a project is linked"
ok "Rapport's lazy card: $(printf '%s' "$frame" | grep -oE 'linked-record__meta">[^<]*' | head -n 1 | sed 's/.*">//')"

before="$(cairn_fetched)"
chip="$(cairn_get "$cairn_jar_owner" "/projects/$project_id/linked_records")"
after="$(cairn_fetched)"
[ "$before" = "0.0" ] && [ "$after" != "0.0" ] || fail "loading the project's chip did not fetch Rapport's preview live (fetched_at $before then $after)"
grep -q 'POST "/api/link/v1/previews"' "$scratch/rapport.log" || fail "Rapport's log shows no POST /api/link/v1/previews"
contains "$chip" "Website rebuild" || fail "Cairn's chip does not show the deal"
contains "$chip" "Acme Rebuild Co" || fail "Cairn's chip does not show the deal's company"
contains "$chip" "as of" || fail "Cairn's chip shows no live preview"
contains "$chip" "48250" && fail "Cairn's chip shows the deal value"
contains "$chip" "48,250" && fail "Cairn's chip shows the deal value"
ok "Cairn's team-only chip: deal, company and status from Rapport"

got="$(cairn_form "$cairn_jar_owner" POST "/projects/$project_id/memberships" \
  --data-urlencode "membership[member_id]=$(cairn_ruby 'print Member.find_by!(email_address: "client@example.com").id')" -d 'membership[role]=client')"
[ "${got%% *}" = "303" ] || fail "adding a client to the project gave '$got'"
got="$(cairn_form "$cairn_jar_client" POST /session --data-urlencode email_address=client@example.com --data-urlencode password=cairn-client-pass)"
[ "${got%% *}" = "302" ] || fail "cairn client sign-in gave '$got'"
got="$(curl -sS -b "$cairn_jar_client" -o /dev/null -w '%{http_code}' "$project_url")"
[ "$got" = "200" ] || fail "the client cannot open the project ($got), so the chip check means nothing"
got="$(curl -sS -b "$cairn_jar_client" -o "$W/client-chip.html" -w '%{http_code}' "$project_url/linked_records")"
[ "$got" = "404" ] || fail "a client got $got for the project's deal chip, not 404"
contains "$(curl -sS -b "$cairn_jar_client" "$project_url")" "linked_records" && fail "the project page asks for the chip for a client"
ok "a client on the project gets 404 for the chip, and the page never asks for it"

# The same calls on the wire, by the harness acting as each peer.
api "$W/previews-cairn.json" POST "$C/api/link/v1/previews" "$r_to_c_token" \
  "{\"protocol\":\"link/v1\",\"refs\":[{\"url\":\"$project_url\"},{\"type\":\"project\",\"id\":\"999999\"}]}" > "$W/status"
[ "$(cat "$W/status")" = "200" ] || fail "Cairn previews gave $(cat "$W/status"): $(cat "$W/previews-cairn.json")"
schema_ok "$W/previews-cairn.json" previews-response
[ "$(jget "$W/previews-cairn.json" 'd["previews"][0]["preview"]["url"]')" = "$project_url" ] || fail "Cairn's preview of the project is missing"
[ "$(jget "$W/previews-cairn.json" 'd["previews"][1]["preview"]')" = "null" ] || fail "Cairn previewed a project that does not exist"
api "$W/previews-rapport.json" POST "$R/api/link/v1/previews" "$c_to_r_token" \
  "{\"protocol\":\"link/v1\",\"refs\":[{\"url\":\"$deal_url\"},{\"url\":\"$R/contacts/$contact_id\"}]}" > "$W/status"
[ "$(cat "$W/status")" = "200" ] || fail "Rapport previews gave $(cat "$W/status"): $(cat "$W/previews-rapport.json")"
schema_ok "$W/previews-rapport.json" previews-response
[ "$(jget "$W/previews-rapport.json" 'd["previews"][0]["preview"]["subtitle"]')" = "Acme Rebuild Co" ] || fail "Rapport's deal preview has no company subtitle"
[ "$(jget "$W/previews-rapport.json" 'd["previews"][1]["preview"]')" = "null" ] || fail "Rapport previewed a contact"
grep -q '48250' "$W/previews-rapport.json" && fail "Rapport's preview carries the deal value"
grep -q 'avery' "$W/previews-rapport.json" && fail "Rapport's preview carries contact data"
ok "both POST /api/link/v1/previews answers are valid previews-response.schema.json; unlinked and missing records are null"

# ------------------------------------------------------- a signed Cairn event

step "events: completing a Cairn to-do list pushes a signed event onto the deal's timeline"
last_activity_before="$(rapport_ruby "print Deal.find($deal_id).last_activity_at.to_i")"
complete_list() { # list name, to-do title
  got="$(cairn_form "$cairn_jar_owner" POST "/projects/$project_id/todo_lists" --data-urlencode "todo_list[name]=$1")"
  case "$got" in "303 $project_url/todo_lists/"*) ;; *) fail "starting the to-do list '$1' gave '$got'" ;; esac
  list_url="${got#303 }"
  got="$(cairn_form "$cairn_jar_owner" POST "${list_url#"$C"}/todos" --data-urlencode "todo[title]=$2")"
  [ "${got%% *}" = "303" ] || fail "adding a to-do gave '$got'"
  completion="$(cairn_get "$cairn_jar_owner" "${list_url#"$C"}" | grep -oE "/projects/$project_id/todos/[0-9]+/completion" | head -n 1 || true)"
  [ -n "$completion" ] || fail "the list '$1' has no to-do to complete"
  got="$(cairn_form "$cairn_jar_owner" POST "$completion")"
  [ "${got%% *}" = "303" ] || fail "completing the to-do gave '$got'"
}
complete_list "Launch checklist" "Ship the site"
wait_for_page "/deals/$deal_id" "Cairn: To-do list &#39;Launch checklist&#39; completed (1 of 1 done)" \
  "Rapport's deal timeline never showed Cairn's todo_list.completed"

note="$(rapport_ruby "
  a = Activity.where(subject_type: 'Deal', subject_id: $deal_id, system_entry: true).where('body LIKE ?', '%Launch checklist%').to_a
  e = a.first
  r = e && LinkReceivedEvent.find_by(event_id: e.link_event_id)
  doc = e && { kind: e.kind, system_entry: e.system_entry, agent_name: e.agent_name, subject: { type: 'Deal', id: e.subject_id.to_s },
    body: e.body, url: e.link_url, occurred_at: e.occurred_at.utc.iso8601, link_event_id: e.link_event_id }
  File.write('$W/timeline-entry.json', JSON.generate(doc)) if doc
  puts [ a.size, e&.link_event_id, r&.received_via, r&.outcome, Deal.find($deal_id).last_activity_at.to_i ].join('|')")"
IFS='|' read -r notes event_id via outcome last_activity_after <<EOF
$note
EOF
[ "$notes" = "1" ] || fail "the deal has $notes timeline entries for the completed list, not 1"
schema_ok "$W/timeline-entry.json" rapport-timeline-entry
[ "$via" = "push" ] && [ "$outcome" = "noted" ] || fail "Rapport received the event via '$via' with outcome '$outcome'"
[ "$last_activity_after" = "$last_activity_before" ] || fail "the system entry changed the deal's last_activity_at"
delivery="$(cairn_ruby "e = Link::Event.find_by(event_id: '$event_id'); puts [ e&.event_type, e&.delivery_state, e&.attempts ].join('|')")"
[ "$delivery" = "todo_list.completed|delivered|1" ] || fail "Cairn's outbox shows '$delivery' for $event_id"
ok "Cairn delivered $event_id on the first push; Rapport wrote one system_entry note by agent_name \"Cairn\" (valid rapport-timeline-entry.schema.json), last_activity_at unchanged"

# Pull feeds on both sides, then the push receiver's checks with the real secret.
got="$(api "$W/events-cairn.json" GET "$C/api/link/v1/events?limit=100" "$r_to_c_token")"
[ "$got" = "200" ] || fail "Cairn's pull feed gave $got: $(cat "$W/events-cairn.json")"
schema_ok "$W/events-cairn.json" "events-page+rapport-cairn-events"
types="$(jget "$W/events-cairn.json" '" ".join(e["type"] for e in d["events"])')"
contains "$types" "project.created" && contains "$types" "todo_list.completed" || fail "Cairn's pull feed has '$types'"
python3 -c '
import json, sys
page = json.load(open(sys.argv[1]))
event = next(e for e in page["events"] if e["id"] == sys.argv[2])
open(sys.argv[3], "w").write(json.dumps(event, separators=(",", ":")))' "$W/events-cairn.json" "$event_id" "$W/event.json"
schema_ok "$W/event.json" event-envelope rapport-cairn-events
[ "$(jget "$W/event.json" 'd["links"][0]["url"]')" = "$deal_url" ] || fail "the event does not link the deal"
got="$(api "$W/events-rapport.json" GET "$R/api/link/v1/events" "$c_to_r_token")"
[ "$got" = "200" ] || fail "Rapport's pull feed gave $got"
schema_ok "$W/events-rapport.json" "events-page+rapport-cairn-events"
ok "both GET /api/link/v1/events pages are valid (Cairn's: $types)"

sign() { # timestamp, file signed; prints a Standard Webhooks v1 signature with Rapport's inbound secret
  python3 -c '
import base64, hashlib, hmac, sys
secret, msg_id, ts, path = sys.argv[1:5]
key = base64.b64decode(secret.split("_", 1)[1])
body = open(path, "rb").read()
print("v1," + base64.b64encode(hmac.new(key, f"{msg_id}.{ts}.".encode() + body, hashlib.sha256).digest()).decode())' \
    "$r_inbound_secret" "$event_id" "$1" "$2"
}
signed_post() { # out, body-file, timestamp, signature; prints the status
  curl -sS -o "$1" -w '%{http_code}' -X POST -H "Authorization: Bearer $c_to_r_token" -H 'Content-Type: application/json' \
    -H "webhook-id: $event_id" -H "webhook-timestamp: $3" -H "webhook-signature: $4" --data-binary "@$2" "$R/api/link/v1/events"
}
now="$(date +%s)"
got="$(signed_post "$W/replay.out" "$W/event.json" "$now" "$(sign "$now" "$W/event.json")")"
case "$got" in 200|204) ;; *) fail "replaying the delivered event with a fresh signature gave $got" ;; esac
sed 's/Launch checklist/Launch checklisT/' "$W/event.json" > "$W/tampered.json"
got="$(signed_post "$W/tampered.out" "$W/tampered.json" "$now" "$(sign "$now" "$W/event.json")")"
[ "$got" = "401" ] && [ "$(jget "$W/tampered.out" 'd["error"]["code"]')" = "signature_invalid" ] || fail "a tampered body gave $got $(cat "$W/tampered.out")"
schema_ok "$W/tampered.out" error
stale="$((now - 301))"
got="$(signed_post "$W/stale.out" "$W/event.json" "$stale" "$(sign "$stale" "$W/event.json")")"
[ "$got" = "401" ] && [ "$(jget "$W/stale.out" 'd["error"]["code"]')" = "timestamp_out_of_window" ] || fail "a stale timestamp gave $got $(cat "$W/stale.out")"
schema_ok "$W/stale.out" error
notes="$(rapport_ruby "print Activity.where(link_event_id: '$event_id').count")"
[ "$notes" = "1" ] || fail "after the replay the event has $notes timeline entries"
ok "Rapport dedupes a re-signed replay, refuses a tampered body (signature_invalid) and a stale timestamp (timestamp_out_of_window)"

# ---------------------------------------------------------- pause and resume

step "pause and resume on each side"
expect_paused() { # app, base, token
  got="$(api "$W/paused-$1.json" POST "$2/api/link/v1/previews" "$3" "{\"protocol\":\"link/v1\",\"refs\":[{\"url\":\"$deal_url\"}]}")"
  [ "$got" = "423" ] && [ "$(jget "$W/paused-$1.json" 'd["error"]["code"]')" = "connection_paused" ] \
    || fail "$1 answered a paused connection with $got $(cat "$W/paused-$1.json")"
  schema_ok "$W/paused-$1.json" error
  got="$(api "$W/connection-paused-$1.json" GET "$2/api/link/v1/connection" "$3")"
  [ "$got" = "200" ] || fail "GET /connection on paused $1 gave $got"
  schema_ok "$W/connection-paused-$1.json" connection
  [ "$(jget "$W/connection-paused-$1.json" 'd["status"] + "/" + str(d["status_reason"])')" = "paused/owner" ] \
    || fail "$1 reports $(jget "$W/connection-paused-$1.json" 'd["status"] + "/" + str(d["status_reason"])')"
}
expect_active() { # app, base, token
  got="$(api "$W/connection-resumed-$1.json" GET "$2/api/link/v1/connection" "$3")"
  [ "$got" = "200" ] && [ "$(jget "$W/connection-resumed-$1.json" 'd["status"]')" = "active" ] || fail "$1 is not active again ($got)"
  schema_ok "$W/connection-resumed-$1.json" connection
}

got="$(cairn_form "$cairn_jar_owner" POST "/admin/connected_apps/$c_conn_id/pause")"
[ "${got%% *}" = "303" ] || fail "pausing in Cairn gave '$got'"
expect_paused cairn "$C" "$r_to_c_token"
complete_list "Kickoff" "Hold the kickoff"
sleep 2
contains "$(rapport_get "/deals/$deal_id")" "Kickoff" && fail "Cairn pushed an event while paused"
state="$(cairn_ruby "puts Link::Event.where(event_type: 'todo_list.completed').order(:id).last.delivery_state")"
[ "$state" = "pending" ] || fail "the event made while paused is '$state' in Cairn's outbox, not pending"
ok "Cairn paused: 423 connection_paused, GET /connection still answers (paused/owner), the outbox holds the new event"
got="$(cairn_form "$cairn_jar_owner" POST "/admin/connected_apps/$c_conn_id/resume")"
[ "${got%% *}" = "303" ] || fail "resuming in Cairn gave '$got'"
contains "$(cairn_get "$cairn_jar_owner" /admin/connected_apps)" "Resumed Rapport" || fail "Cairn did not resume the connection"
expect_active cairn "$C" "$r_to_c_token"
wait_for_page "/deals/$deal_id" "Cairn: To-do list &#39;Kickoff&#39; completed (2 of 2 done)" "the event held while paused never arrived after resume"
ok "Cairn resumed after checking Rapport's GET /connection; the held event was delivered"

got="$(rapport_form PATCH "/settings/connected_apps/$r_conn_id/pause")"
[ "${got%% *}" = "303" ] || fail "pausing in Rapport gave '$got'"
expect_paused rapport "$R" "$c_to_r_token"
ok "Rapport paused: 423 connection_paused, GET /connection still answers (paused/owner)"
got="$(rapport_form PATCH "/settings/connected_apps/$r_conn_id/resume")"
[ "${got%% *}" = "303" ] || fail "resuming in Rapport gave '$got'"
contains "$(rapport_get /settings/connected_apps)" "Resumed Cairn" || fail "Rapport did not resume the connection"
expect_active rapport "$R" "$c_to_r_token"
ok "Rapport resumed after checking Cairn's GET /connection"

# ------------------------------------------------------------- disconnect

step "disconnect from Rapport: DELETE /api/link/v1/connection reaches Cairn"
got="$(rapport_form PATCH "/settings/connected_apps/$r_conn_id/disconnect")"
[ "${got%% *}" = "303" ] || fail "disconnecting in Rapport gave '$got'"
tries=0
until [ "$(cairn_ruby "print Link::Connection.find($c_conn_id).status")" = "revoked" ]; do
  tries=$((tries + 1))
  [ "$tries" -lt 10 ] || fail "Cairn never marked the connection revoked"
  sleep 1
done
c_final="$(cairn_ruby "c = Link::Connection.find($c_conn_id); print [ c.status, c.status_reason ].join('/')")"
r_final="$(rapport_ruby "c = LinkConnection.find($r_conn_id); print [ c.status, c.status_reason, c.peer_revoke_pending ].join('/')")"
[ "$c_final" = "revoked/peer_revoked" ] || fail "Cairn's connection is $c_final"
[ "$r_final" = "revoked/owner/false" ] || fail "Rapport's connection is $r_final (status/reason/peer_revoke_pending)"
for pair in "cairn $C $r_to_c_token" "rapport $R $c_to_r_token"; do
  set -- $pair
  got="$(api "$W/revoked-$1.json" GET "$2/api/link/v1/connection" "$3")"
  [ "$got" = "401" ] || fail "$1 answered a revoked connection's token with $got"
  schema_ok "$W/revoked-$1.json" error
  code_seen="$(jget "$W/revoked-$1.json" 'd["error"]["code"]')"
  case "$code_seen" in connection_revoked|unauthorized) ;; *) fail "$1 answered a revoked token with $code_seen" ;; esac
done
ok "both sides revoked (cairn: peer_revoked, which only Rapport's DELETE /api/link/v1/connection sets; rapport: owner); old tokens get 401 on both"
frame="$(rapport_get "/deals/$deal_id/links")"
contains "$frame" "as of" && fail "the deal still shows a live preview after disconnecting"
ok "the deal's link degraded to a plain address"

# -------------------------------------------------------- zero PII, no tokens

step "discovery still reveals nothing; no credential reached a log"
for pair in "cairn $C" "rapport $R"; do
  app="${pair%% *}" base="${pair#* }"
  api "$W/discovery-after-$app.json" GET "$base/.well-known/lipford-dutch.json" >/dev/null
  schema_ok "$W/discovery-after-$app.json" discovery
  for secret in owner@example.com client@example.com "Cairn Owner" "Rapport Owner" "Casey Client" "Website rebuild" "Acme Rebuild Co" Avery; do
    grep -qiF "$secret" "$W/discovery-after-$app.json" && fail "$app discovery reveals '$secret'"
  done
done
for secret in "$r_to_c_token" "$c_to_r_token" "$r_inbound_secret" "$code"; do
  for log in "$scratch/cairn.log" "$scratch/rapport.log" "$CAIRN_DIR/log/test.log" "$RAPPORT_DIR/log/development.log"; do
    [ -f "$log" ] || continue
    grep -qF "${secret#*_}" "$log" && fail "a Link credential (${secret%%_*}_…) is in $log (SPEC §2.4: credentials are never logged)"
  done
done
ok "zero PII in discovery after real data exists; no token, signing secret or pairing code in either server log"

printf '\ne2e-rapport-cairn: ok (cairn %s, rapport %s)\n' \
  "$(git -C "$CAIRN_DIR" rev-parse --short HEAD 2>/dev/null || echo '?')" "$(git -C "$RAPPORT_DIR" rev-parse --short HEAD 2>/dev/null || echo '?')"
