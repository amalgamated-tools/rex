#!/bin/bash
# Tests scripts/new-instance.sh against a fake curl that plays the Render API, so nothing
# real is created. Needs bash and jq. Run from the repo root:
#   tests/new-instance-test.sh
set -u
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }
script=$PWD/scripts/new-instance.sh
work=$(mktemp -d) || { echo "failed to create a temporary directory" >&2; exit 1; }
trap 'rm -rf "$work"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }

# Fake curl: logs "METHOD PATH" (and the body of POST /services) and answers from the
# scenario in $FAKE_SCENARIO. Mimics curl -f: exit 22 on an HTTP error.
mkdir -p "$work/bin"
cat > "$work/bin/curl" <<'EOF'
#!/bin/bash
method=GET url= body=
while [ $# -gt 0 ]; do
  case $1 in
    -X) method=$2; shift 2 ;;
    -d) body=$2; shift 2 ;;
    -H) shift 2 ;;
    https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
path=${url#https://api.render.com/v1}
echo "$method ${path%%\?*}" >> "$FAKE_LOG"
[ "$path" = /services ] && [ "$method" = POST ] && printf '%s' "$body" > "$FAKE_LOG.body"
fail() { echo "curl: (22) The requested URL returned error: 500" >&2; exit 22; }
case "$method ${path%%\?*}" in
  "GET /services") [ "$FAKE_SCENARIO" = services-fail ] && fail; echo "${FAKE_SERVICES:-[]}" ;;
  "GET /env-groups") [ "$FAKE_SCENARIO" = groups-fail ] && fail; echo "${path#*\?}" > "$FAKE_LOG.query"
    groups=$FAKE_GROUPS; [ -n "$groups" ] || groups='[{"id":"evg-1","name":"rex-shared"}]'
    case $path in *cursor=*) groups=${FAKE_GROUPS_PAGE2:-[]} ;; esac
    echo "$groups" ;;
  "POST /services") echo '{"service":{"id":"srv-1"},"deployId":"dep-0"}' ;;
  "POST /env-groups/evg-1/services/srv-1") [[ $FAKE_SCENARIO == link-fails* ]] && fail; echo '{}' ;;
  "POST /services/srv-1/suspend") [ "$FAKE_SCENARIO" = link-fails-suspend-fails ] && fail; echo '{}' ;;
  "POST /services/srv-1/deploys/dep-0/cancel") [ "$FAKE_SCENARIO" = cancel-fails ] && fail; echo '{}' ;;
  "POST /services/srv-1/deploys") echo '{"id":"dep-1"}' ;;
  *) echo "fake curl: unexpected $method $path" >&2; exit 22 ;;
esac
EOF
chmod +x "$work/bin/curl"
jqdir=$(dirname "$(command -v jq)")

ni() { # SCENARIO [ARGS...]: run the script with the fake API; sets out, status, calls
  local scenario=$1; shift
  : > "$work/log"; rm -f "$work/log.body"
  out=$(env -i PATH="$work/bin:$jqdir:/usr/bin:/bin" HOME="$work/home" \
    RENDER_API_KEY=test-key FAKE_LOG="$work/log" FAKE_SCENARIO="$scenario" \
    FAKE_SERVICES="${FAKE_SERVICES:-[]}" FAKE_GROUPS="${FAKE_GROUPS:-}" \
    FAKE_GROUPS_PAGE2="${FAKE_GROUPS_PAGE2:-}" sh "$script" --owner tea-test "$@" 2>&1)
  status=$?
  calls=$(tr '\n' '|' < "$work/log")
}

# Success: create, link, cancel the first deploy, start a new one, in that order.
ni ok
check "success exits 0" '(( status == 0 ))'
check "success makes the calls in order" \
  '[[ $calls == "GET /services|GET /env-groups|POST /services|POST /env-groups/evg-1/services/srv-1|POST /services/srv-1/deploys/dep-0/cancel|POST /services/srv-1/deploys|" ]]'
check "success reports the new deploy" '[[ $out == *"started deploy dep-1"* ]]'
body=$(cat "$work/log.body" 2>/dev/null)
check "payload: worker named rex-va-1 in virginia with a disk" \
  '[[ $(jq -r "[.type,.name,.serviceDetails.region,.serviceDetails.disk.mountPath]|join(\" \")" <<<"$body") == "background_worker rex-va-1 virginia /data" ]]'
check "payload: sets REX_REQUIRE_AUTHKEY=1" \
  '[[ $(jq -r ".envVars[]|select(.key==\"REX_REQUIRE_AUTHKEY\").value" <<<"$body") == 1 ]]'
check "payload: no environmentId when the group is not in a project" \
  '[[ $(jq "has(\"environmentId\")" <<<"$body") == false && $out != *"env: "* ]]'

# A group in a project environment only links to services in that environment.
FAKE_GROUPS='[{"envGroup":{"id":"evg-1","name":"rex-shared","environmentId":"evm-1"}}]' ni ok
check "creates the worker in the group's environment" \
  '(( status == 0 )) && [[ $(jq -r .environmentId "$work/log.body") == evm-1 && $calls == *"POST /env-groups/evg-1/services/srv-1|"* ]]'

# Name picking skips names in use.
FAKE_SERVICES='[{"service":{"name":"rex-va-1"}},{"service":{"name":"rex-va-2"}}]' ni ok --dry-run
check "picks the next free name" '[[ $out == *"name:   rex-va-3"* ]]'
check "dry run creates nothing" '[[ $calls != *POST* ]]'

# Linking fails: suspend the worker, exit non-zero, never deploy.
ni link-fails
check "link failure exits non-zero" '(( status != 0 ))'
check "link failure suspends the worker" '[[ $calls == *"POST /services/srv-1/suspend|"* && $out == *"suspended srv-1"* ]]'
check "link failure starts no deploy" '[[ $calls != *"POST /services/srv-1/deploys|"* ]]'

# Linking and suspending both fail: say so, and don't claim it's suspended.
ni link-fails-suspend-fails
check "failed suspend is reported" '(( status != 0 )) && [[ $out == *"suspending srv-1 failed too"* ]]'

# Cancel loses the race (the first deploy already finished): keep going.
ni cancel-fails
check "failed cancel still deploys" '(( status == 0 )) && [[ $out == *"could not cancel"* && $out == *"started deploy dep-1"* ]]'

# API failures during lookups are reported, not mistaken for "not found".
ni groups-fail
check "failed group lookup is reported" '(( status != 0 )) && [[ $out == *"could not look up env group"* && $calls != *POST* ]]'
ni groups-fail --dry-run
check "failed group lookup fails a dry run too" '(( status != 0 )) && [[ $out == *"could not look up env group"* ]]'
ni services-fail --dry-run
check "failed service listing is reported" '(( status != 0 )) && [[ $out == *"could not list services"* ]]'

# Env group matching: exact name only, exactly one, and the name is URL-encoded.
FAKE_GROUPS='[{"id":"evg-x","name":"other"},{"envGroup":{"id":"evg-1","name":"rex-shared"}}]' ni ok
check "an unrelated first group is skipped" '(( status == 0 )) && [[ $calls == *"POST /env-groups/evg-1/services/srv-1|"* && $calls != *evg-x* ]]'
FAKE_GROUPS='[{"id":"evg-1","name":"rex-shared"},{"id":"evg-2","name":"rex-shared"}]' ni ok
check "duplicate group names stop before creating anything" '(( status != 0 )) && [[ $out == *"2 env groups named rex-shared"* && $calls != *POST* ]]'
FAKE_GROUPS='[{"id":"evg-x","name":"rex-shared-old"}]' ni ok
check "a near-miss name counts as not found" '(( status != 0 )) && [[ $out == *"env group rex-shared not found"* && $calls != *POST* ]]'
FAKE_GROUPS='[{"id":"evg-1","name":"rex shared&x"}]' ni ok --dry-run --group 'rex shared&x'
check "the group name is URL-encoded in the lookup" \
  '(( status == 0 )) && [[ $(cat "$work/log.query") == *"name=rex%20shared%26x"* && $out == *"(evg-1)"* ]]'

# Paging: a full first page (100) is followed by the next one.
page_of() { # COUNT NAME: COUNT groups named NAME with cursors, as JSON
  jq -cn --argjson n "$1" --arg name "$2" '[range($n) | {cursor: "c\(.)", envGroup: {id: "evg-u\(.)", name: $name}}]'
}
full_unrelated=$(page_of 100 other)
FAKE_GROUPS=$full_unrelated FAKE_GROUPS_PAGE2='[{"id":"evg-1","name":"rex-shared"}]' ni ok --dry-run
check "a match on the second page is found" '(( status == 0 )) && [[ $out == *"(evg-1)"* ]]'
FAKE_GROUPS=$(jq -c '.[0:99] + [{cursor: "c99", envGroup: {id: "evg-1", name: "rex-shared"}}]' <<<"$full_unrelated") \
  FAKE_GROUPS_PAGE2='[{"id":"evg-2","name":"rex-shared"}]' ni ok
check "a duplicate split across pages is caught" '(( status != 0 )) && [[ $out == *"2 env groups named rex-shared"* && $calls != *POST* ]]'

# Missing configuration.
out=$(env -i PATH="$work/bin:$jqdir:/usr/bin:/bin" HOME="$work/none" RENDER_API_KEY=k sh "$script" --dry-run 2>&1)
check "API key but no CLI config asks for --owner" '[[ $out == *"pass --owner"* ]]'
out=$(env -i PATH="$work/bin:$jqdir:/usr/bin:/bin" HOME="$work/none" sh "$script" --dry-run 2>&1)
check "no key and no CLI config asks to log in" '[[ $out == *"RENDER_API_KEY or run '"'"'render login'"'"'"* ]]'

echo "$fails failure(s)"
exit $((fails > 0))
