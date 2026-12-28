#!/bin/bash
# Create the file crawl configuration for the sample files and run the crawl.
#
# Everything goes through Fess's own HTTP interface, so it works against any
# running stack (including one on non-default ports):
#   1. sign in to the admin console with the form login and make sure an
#      access token with the admin-api permission exists (the Admin API accepts
#      tokens only, never the console session);
#   2. create the file crawl config for file:///data/files/ through the Admin API
#      (an existing config of the same name is reused);
#   3. start the Default Crawler job and wait until the documents are indexed;
#   4. enable the Content Chunk Vector Indexer job (shipped disabled) and run it,
#      which stores the chunk vectors the hybrid search needs; stop if the indexer
#      reports that it skipped the run (the job log says "ok" even then).
#
# Safe to run again: it re-uses the token and the crawl config and simply
# crawls again (unchanged files are skipped by the incremental crawl); the
# indexer only embeds documents that have no vectors yet.
#
#   bash bin/configure.sh               # configure and crawl
#   bash bin/configure.sh --smb         # also crawl the same files over SMB
#                                       # (start the Samba service first:
#                                       #  docker compose --profile smb up -d)
#   CRAWL_TIMEOUT=900 bash bin/configure.sh
#   VECTOR_TIMEOUT=3600 bash bin/configure.sh   # seconds to wait for the indexer
set -euo pipefail

WITH_SMB=false
for arg in "$@"; do
  case "${arg}" in
    --smb) WITH_SMB=true ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "Unknown option: ${arg} (see --help)" >&2; exit 2 ;;
  esac
done

cd "$(dirname "${BASH_SOURCE[0]}")/.."

if [ -f ./.env ]; then
  set -a
  # shellcheck disable=SC1091
  . ./.env
  set +a
fi

BASE="http://localhost:${FESS_HTTP_PORT:-8080}"
ADMIN_USER="${FESS_ADMIN_USER:-admin}"
ADMIN_PASSWORD="${FESS_ADMIN_PASSWORD:-admin}"
TOKEN_NAME="${FESS_TOKEN_NAME:-filesearch-dev}"
CONFIG_NAME="${FESS_CRAWL_CONFIG_NAME:-Sample Files}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-300}"
CRAWL_TIMEOUT="${CRAWL_TIMEOUT:-600}"
VECTOR_TIMEOUT="${VECTOR_TIMEOUT:-1800}"

COOKIES="$(mktemp)"
trap 'rm -f "${COOKIES}"' EXIT

log() { printf '[configure] %s\n' "$*"; }
die() { printf '[configure] ERROR: %s\n' "$*" >&2; exit 1; }

# jget '<python expression over d>' reads JSON on stdin.
jget() { python3 -c 'import json,sys; d=json.load(sys.stdin); print('"$1"')'; }

# ---------------------------------------------------------------------------
# 1. Wait for Fess
# ---------------------------------------------------------------------------
log "Waiting for ${BASE}/api/v2/health (up to ${HEALTH_TIMEOUT}s)..."
deadline=$((SECONDS + HEALTH_TIMEOUT))
healthy() {
  curl -sf -m 5 "${BASE}/api/v2/health" 2>/dev/null \
    | jget 'd["response"]["status"] == 0 and d["response"]["engine"]["status"] in ("GREEN", "YELLOW")' 2>/dev/null
}
until [ "$(healthy || true)" = "True" ]; do
  [ "${SECONDS}" -lt "${deadline}" ] || die "Fess did not become healthy. Check: docker compose logs fess01"
  sleep 3
done
log "Fess is healthy."

# ---------------------------------------------------------------------------
# 2. Admin console session and access token
# ---------------------------------------------------------------------------
form_token() { sed -n 's/.*name="lastaflute.action.TRANSACTION_TOKEN" value="\([^"]*\)".*/\1/p' | head -1; }

page="$(curl -sf -m 30 -c "${COOKIES}" -b "${COOKIES}" "${BASE}/login/")"
tt="$(printf '%s' "${page}" | form_token)"
[ -n "${tt}" ] || die "Could not read the login form token from ${BASE}/login/."
curl -s -m 30 -o /dev/null -c "${COOKIES}" -b "${COOKIES}" \
  --data-urlencode "lastaflute.action.TRANSACTION_TOKEN=${tt}" \
  --data-urlencode "username=${ADMIN_USER}" --data-urlencode "password=${ADMIN_PASSWORD}" \
  --data-urlencode "login=Login" "${BASE}/login/"
landing="$(curl -s -m 30 -o /dev/null -w '%{redirect_url}' -b "${COOKIES}" "${BASE}/admin/")"
case "${landing}" in
  */admin/dashboard/*) ;;
  *) die "Admin login failed for user '${ADMIN_USER}' (landing page: '${landing}'). Set FESS_ADMIN_USER / FESS_ADMIN_PASSWORD (Fess does not accept the shipped 'admin' password: sign in once, change it, then set it in .env)." ;;
esac
log "Signed in to the admin console as ${ADMIN_USER}."

# Print the id of the access token named TOKEN_NAME (empty if none).
find_token_id() {
  curl -sf -m 30 -b "${COOKIES}" "${BASE}/admin/accesstoken/" | NAME="${TOKEN_NAME}" python3 -c '
import os, re, sys
html = sys.stdin.read()
m = re.search(r"data-href=\"/admin/accesstoken/details/4/([^\"]+)\"[^>]*>\s*<td>" + re.escape(os.environ["NAME"]) + r"</td>", html)
print(m.group(1) if m else "")'
}

token_id="$(find_token_id)"
if [ -z "${token_id}" ]; then
  log "Creating access token '${TOKEN_NAME}' (permission {role}admin-api)..."
  page="$(curl -sf -m 30 -b "${COOKIES}" -c "${COOKIES}" "${BASE}/admin/accesstoken/createnew/")"
  tt="$(printf '%s' "${page}" | form_token)"
  created_time="$(printf '%s' "${page}" | sed -n 's/.*name="createdTime" value="\([^"]*\)".*/\1/p' | head -1)"
  curl -s -m 30 -o /dev/null -b "${COOKIES}" -c "${COOKIES}" \
    --data-urlencode "lastaflute.action.TRANSACTION_TOKEN=${tt}" \
    --data-urlencode "crudMode=1" --data-urlencode "createdBy=${ADMIN_USER}" --data-urlencode "createdTime=${created_time}" \
    --data-urlencode "name=${TOKEN_NAME}" --data-urlencode "permissions={role}admin-api" \
    --data-urlencode "parameterName=" --data-urlencode "expires=" --data-urlencode "create=Create" \
    "${BASE}/admin/accesstoken/create"
  token_id="$(find_token_id)"
  [ -n "${token_id}" ] || die "The access token was not created."
fi
TOKEN="$(curl -sf -m 30 -b "${COOKIES}" "${BASE}/admin/accesstoken/details/4/${token_id}" \
         | tr '\n' ' ' | sed -n 's/.*<th>Token<\/th>[[:space:]]*<td>[[:space:]]*<span[^>]*data-secret="\([^"]*\)".*/\1/p')"
[ -n "${TOKEN}" ] || die "Could not read the access token value."

api() { curl -s -m 60 -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' "$@"; }

status="$(api "${BASE}/api/admin/fileconfig/settings" | jget 'd["response"]["status"]')"
[ "${status}" = "0" ] || die "The Admin API rejected the access token (status ${status})."
log "Admin API access token '${TOKEN_NAME}' is ready."

# ---------------------------------------------------------------------------
# 3. File crawl configuration
# ---------------------------------------------------------------------------
# ensure_file_config <name> <paths> <sort order>: print the id of the config
# with that name, creating it when it does not exist yet.
ensure_file_config() {
  local name="$1" paths="$2" sort_order="$3" id body resp
  id="$(api "${BASE}/api/admin/fileconfig/settings?size=100" | NAME="${name}" python3 -c '
import json, os, sys
d = json.load(sys.stdin)["response"]["settings"]
print(next((s["id"] for s in d if s["name"] == os.environ["NAME"]), ""))')"
  if [ -n "${id}" ]; then
    log "File crawl config '${name}' already exists (${id}); reusing it." >&2
  else
    # The Admin API takes snake_case field names (num_of_thread, not numOfThread).
    # "{role}guest" makes the documents visible to anonymous users.
    body="$(NAME="${name}" PATHS="${paths}" SORT_ORDER="${sort_order}" python3 -c '
import json, os
print(json.dumps({
    "name": os.environ["NAME"],
    "description": "Sample file tree (see bin/generate_sample.py)",
    "paths": os.environ["PATHS"],
    "num_of_thread": 3,
    "interval_time": 0,
    "boost": 1.0,
    "available": "true",
    "sort_order": int(os.environ["SORT_ORDER"]),
    "permissions": "{role}guest",
}))')"
    resp="$(api -X POST "${BASE}/api/admin/fileconfig/setting" -d "${body}")"
    [ "$(printf '%s' "${resp}" | jget 'd["response"]["status"]')" = "0" ] || die "Creating the crawl config '${name}' failed: ${resp}"
    id="$(printf '%s' "${resp}" | jget 'd["response"]["id"]')"
    log "Created file crawl config '${name}' (${id}) for ${paths}" >&2
  fi
  printf '%s' "${id}"
}

ensure_file_config "${CONFIG_NAME}" "file:///data/files/" 0 >/dev/null
expected="$(find ./data/files -type f 2>/dev/null | wc -l | tr -d ' ')"

if [ "${WITH_SMB}" = "true" ]; then
  # Looked up by the container_name that compose.yaml pins, not with `docker compose ps`: this
  # script does not know the project name of a stack started with `docker compose -p <name>`.
  [ "$(docker container inspect -f '{{.State.Status}}' filesearch-samba01 2>/dev/null)" = "running" ] \
    || die "The samba01 service is not running. Start it with: docker compose --profile smb up -d (with the same -p, if you use one)"
  smb_id="$(ensure_file_config "${CONFIG_NAME} (SMB)" "smb://samba01/share/" 1)"
  have_auth="$(api "${BASE}/api/admin/fileauth/settings?size=100" | ID="${smb_id}" python3 -c '
import json, os, sys
d = json.load(sys.stdin)["response"]["settings"]
print(any(s.get("file_config_id") == os.environ["ID"] for s in d))')"
  if [ "${have_auth}" = "True" ]; then
    log "File authentication for samba01 already exists; reusing it."
  else
    # Port 0 means "the default port". A port such as 445 would only match
    # smb://samba01:445/..., never smb://samba01/share/.
    body="$(ID="${smb_id}" python3 -c '
import json, os
print(json.dumps({"hostname": "samba01", "port": 0, "protocol_scheme": "SAMBA", "username": "filesearch",
                  "password": "filesearch", "file_config_id": os.environ["ID"]}))')"
    resp="$(api -X POST "${BASE}/api/admin/fileauth/setting" -d "${body}")"
    [ "$(printf '%s' "${resp}" | jget 'd["response"]["status"]')" = "0" ] || die "Creating the file authentication failed: ${resp}"
    log "Created file authentication for samba01 (user filesearch)."
  fi
  expected=$((expected * 2))
fi

# ---------------------------------------------------------------------------
# 4. Crawl and wait for the index
# ---------------------------------------------------------------------------
job_running() { api "${BASE}/api/admin/scheduler/setting/default_crawler" | jget 'd["response"]["setting"]["running"]'; }
doc_count() { curl -s -m 30 "${BASE}/api/v2/search?q=*&num=1" | jget 'd["response"].get("record_count", 0)' 2>/dev/null || echo 0; }

if [ "$(job_running)" = "True" ]; then
  log "The Default Crawler is already running; waiting for it."
else
  resp="$(api -X PUT "${BASE}/api/admin/scheduler/default_crawler/start")"
  [ "$(printf '%s' "${resp}" | jget 'd["response"]["status"]')" = "0" ] || die "Starting the Default Crawler failed: ${resp}"
  log "Started the Default Crawler."
  sleep 3
fi

log "Waiting for the crawl to finish (up to ${CRAWL_TIMEOUT}s; expecting ${expected} documents)..."
deadline=$((SECONDS + CRAWL_TIMEOUT))
last=-1
stable=0
while :; do
  count="$(doc_count)"
  running="$(job_running)"
  printf '[configure]   indexed=%s crawler_running=%s\n' "${count}" "${running}"
  if [ "${running}" = "False" ] && [ "${count}" -gt 0 ]; then
    if [ "${count}" = "${last}" ]; then stable=$((stable + 1)); else stable=0; fi
    [ "${stable}" -ge 1 ] && break
  fi
  last="${count}"
  [ "${SECONDS}" -lt "${deadline}" ] || die "Timed out after ${CRAWL_TIMEOUT}s with ${count} documents. See data/fess/var/log/fess/fess-crawler.log"
  sleep 5
done

log "Indexed ${count} documents (expected ${expected})."
if [ "${count}" -lt "${expected}" ]; then
  log "WARNING: $((expected - count)) documents were not indexed. Check Admin > Crawler > Failure URL and data/fess/var/log/fess/fess-crawler.log."
fi

# ---------------------------------------------------------------------------
# 5. Chunk vectors (the semantic half of the hybrid search)
# ---------------------------------------------------------------------------
# Fess embeds documents only from the Content Chunk Vector Indexer job, never at
# crawl time, and ships that job disabled. Enable it and run it once now.
VECTOR_JOB_ID="content-chunk-vector-indexer"
VECTOR_JOB_NAME="Content Chunk Vector Indexer"

vector_job() { api "${BASE}/api/admin/scheduler/setting/${VECTOR_JOB_ID}"; }
# true / false; empty when the job cannot be read.
vector_job_running() { vector_job | jget 'str(d["response"]["setting"].get("running")).lower()' 2>/dev/null || true; }
# "<status> <start time in ms>" of the job-log row with the id $1 (empty until the row exists).
log_row_by_id() {
  api "${BASE}/api/admin/joblog/log/$1" | jget 'd["response"]["log"]["job_status"] + " " + str(d["response"]["log"]["start_time"])' 2>/dev/null || true
}
# The same for the newest row of the indexer (empty if none; the newest rows come first).
log_row_latest() {
  api "${BASE}/api/admin/joblog/logs?size=100" | NAME="${VECTOR_JOB_NAME}" python3 -c '
import json, os, sys
logs = json.load(sys.stdin)["response"].get("logs", [])
print(next((l["job_status"] + " " + str(l["start_time"]) for l in logs if l.get("job_name") == os.environ["NAME"]), ""))' 2>/dev/null || true
}

job="$(vector_job)"
[ "$(printf '%s' "${job}" | jget 'd["response"]["status"]')" = "0" ] || die "The ${VECTOR_JOB_NAME} job was not found: ${job}"
if [ "$(printf '%s' "${job}" | jget 'str(d["response"]["setting"]["available"]).lower()')" != "true" ]; then
  body="$(printf '%s' "${job}" | python3 -c '
import json, sys
s = json.load(sys.stdin)["response"]["setting"]
s["available"] = "true"
print(json.dumps(s))')"
  resp="$(api -X PUT "${BASE}/api/admin/scheduler/setting" -d "${body}")"
  [ "$(printf '%s' "${resp}" | jget 'd["response"]["status"]')" = "0" ] || die "Enabling the ${VECTOR_JOB_NAME} failed: ${resp}"
  log "Enabled the ${VECTOR_JOB_NAME} (schedule unchanged)."
fi

# The start API returns the id of the job-log row of the run it starts. A run that is
# already going (started by its schedule) has no id we know of: wait for the job to stop.
run_id=""
if [ "$(vector_job_running)" = "true" ]; then
  log "The ${VECTOR_JOB_NAME} is already running; waiting for it."
else
  started=false
  for _ in $(seq 1 12); do
    resp="$(api -X PUT "${BASE}/api/admin/scheduler/${VECTOR_JOB_ID}/start")"
    if [ "$(printf '%s' "${resp}" | jget 'd["response"]["status"]')" = "0" ]; then
      run_id="$(printf '%s' "${resp}" | jget 'd["response"].get("job_log_id") or ""')"
      started=true
      log "Started the ${VECTOR_JOB_NAME}."
      break
    fi
    # A job that was just enabled can be started only once the scheduler has picked it up
    # (scheduler.monitor.interval, 30 s by default); a refused start can also mean the
    # schedule started it in the meantime.
    if [ "$(vector_job_running)" = "true" ]; then
      log "The ${VECTOR_JOB_NAME} is already running; waiting for it."
      started=true
      break
    fi
    sleep 10
  done
  [ "${started}" = "true" ] || die "Could not start the ${VECTOR_JOB_NAME}; start it from ${BASE}/admin/scheduler/."
fi

log "Waiting for the ${VECTOR_JOB_NAME} (up to ${VECTOR_TIMEOUT}s)..."
started_at=${SECONDS}
deadline=$((SECONDS + VECTOR_TIMEOUT))
while :; do
  if [ -n "${run_id}" ]; then
    row="$(log_row_by_id "${run_id}")"
    [ -n "${row}" ] || [ $((SECONDS - started_at)) -lt 120 ] || die "The ${VECTOR_JOB_NAME} left no job-log row (id ${run_id}). See ${BASE}/admin/joblog/"
  elif [ "$(vector_job_running)" = "false" ]; then
    row="$(log_row_latest)"
  else
    row=""
  fi
  case "${row%% *}" in
    ""|running) ;;
    *) break ;;
  esac
  [ "${SECONDS}" -lt "${deadline}" ] || die "Timed out after ${VECTOR_TIMEOUT}s waiting for the ${VECTOR_JOB_NAME}. See ${BASE}/admin/joblog/"
  sleep 5
done
run_status="${row%% *}"
run_start_ms="${row#* }"
[ "${run_status}" = "ok" ] || die "The ${VECTOR_JOB_NAME} ended with status '${run_status}'. See ${BASE}/admin/joblog/ and data/fess/var/log/fess/fess-chunk.log"

# The job log says "ok" even when the indexer skipped the whole run (embedding model not
# available, vector dimension different from the index, ...): only the summary line the
# indexer logs tells. The newest one since this run began has to be a "Processed ..." line.
result="$(api "${BASE}/api/admin/log/file/$(printf 'fess-chunk.log' | base64)" | START_MS="${run_start_ms}" python3 -c '
import datetime, json, os, sys
start = int(os.environ["START_MS"]) / 1000.0 - 2
marker = "Chunk vector processing result: "
last = ""
for line in sys.stdin:
    if marker not in line:
        continue
    try:
        d = json.loads(line)
        ts = datetime.datetime.strptime(d["@timestamp"], "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=datetime.timezone.utc).timestamp()
    except (ValueError, KeyError):
        continue
    if ts >= start:
        last = d["message"].split(marker, 1)[1]
print(last)' 2>/dev/null || true)"
case "${result}" in
  "Processed "*)
    log "The ${VECTOR_JOB_NAME} finished: ${result}"
    # "Failed/Skipped" also counts the files above the chunk cap, which are skipped for good and
    # that running this again cannot change. The suffix " Failed: n, skipped: n, left pending: n."
    # (Fess 15.9) tells them apart; an older Fess prints only "Failed/Skipped: n." and gets the
    # old warning.
    counts="$(printf '%s' "${result}" | sed -n 's|.* Failed: \([0-9][0-9]*\), skipped: [0-9][0-9]*, left pending: \([0-9][0-9]*\)\..*|\1 \2|p')"
    if [ -n "${counts}" ]; then
      failed="${counts% *}"
      pending="${counts#* }"
      if [ "${pending}" -gt 0 ]; then
        # Typically files that changed while the indexer ran ("Skipped due to concurrent update").
        log "WARNING: ${pending} documents were left pending in this run. Run this script again to pick them up (see data/fess/var/log/fess/fess-chunk.log)."
      fi
      if [ "${failed}" -gt 0 ]; then
        log "WARNING: ${failed} documents failed in this run. Running this script again does not retry them (content_chunker.job.retry_failed is false); see data/fess/var/log/fess/fess-chunk.log for the cause."
      fi
    else
      left="$(printf '%s' "${result}" | sed -n 's|.*Failed/Skipped: \([0-9][0-9]*\)\..*|\1|p')"
      if [ "${left:-0}" -gt 0 ]; then
        log "WARNING: ${left} documents were not vectorized in this run. Run this script again to pick them up (see data/fess/var/log/fess/fess-chunk.log)."
      fi
    fi
    ;;
  "") die "The ${VECTOR_JOB_NAME} finished, but fess-chunk.log has no 'Chunk vector processing result:' line for this run. See data/fess/var/log/fess/fess-chunk.log" ;;
  *) die "The ${VECTOR_JOB_NAME} skipped this run: ${result}" ;;
esac

log "Search UI:  ${BASE}/"
log "Admin:      ${BASE}/admin/  (${ADMIN_USER} / ${ADMIN_PASSWORD})"
log "Access token for /api/admin/* (local development only): ${TOKEN}"
log "PDF / Office thumbnails appear after the Thumbnail Generator job runs (every minute)."
