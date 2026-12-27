#!/bin/sh
# Create another rex instance on Render, named rex-<region>-<n> (the next free n), with a
# persistent disk and the shared env group (TS_AUTHKEY, REX_OVERLAY_REPO, REX_OVERLAY_TOKEN).
# The service name is also the tailnet hostname, so it shows up as <name>.<tailnet>.ts.net.
#
# Usage: scripts/new-instance.sh [--region virginia] [--plan pro] [--disk 20]
#                                [--name NAME] [--group rex-shared] [--owner tea-...]
#                                [--repo URL] [--branch main] [--dry-run]
#
# Needs curl and jq. The API key comes from RENDER_API_KEY, or else from the Render CLI's
# login (~/.render/cli.yaml, refreshed via `render whoami` first), which also gives the
# default workspace (--owner).
set -eu

region=virginia plan=pro disk=20 name= group=rex-shared owner= dry=
repo=https://github.com/amalgamated-tools/rex branch=main
while [ $# -gt 0 ]; do
  case $1 in
    --region) region=$2; shift 2 ;;
    --plan) plan=$2; shift 2 ;;
    --disk) disk=$2; shift 2 ;;
    --name) name=$2; shift 2 ;;
    --group) group=$2; shift 2 ;;
    --owner) owner=$2; shift 2 ;;
    --repo) repo=$2; shift 2 ;;
    --branch) branch=$2; shift 2 ;;
    --dry-run) dry=1; shift ;;
    -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

die() { echo "new-instance: $*" >&2; exit 1; }
command -v jq >/dev/null || die "jq is required"

cli_yaml=${RENDER_CLI_CONFIG_PATH:-$HOME/.render/cli.yaml}
yaml_get() { [ -f "$cli_yaml" ] && sed -n "s/^$1: *//p" "$cli_yaml" | head -1; }
cli_api() { sed -n "/^api:/,/^[^ ]/s/^ *$1: *//p" "$cli_yaml" 2>/dev/null | head -1; }
if [ -n "${RENDER_API_KEY:-}" ]; then
  key=$RENDER_API_KEY
else
  # `render login` stores an expiring OAuth token. Any authenticated CLI call refreshes it
  # when needed, so make one before reading the file, then check it hasn't expired.
  command -v render >/dev/null && render whoami -o json >/dev/null 2>&1 || true
  key=$(cli_api key)
  [ -n "$key" ] || die "set RENDER_API_KEY or run 'render login'"
  exp=$(cli_api expires_at)
  case $exp in ''|*[!0-9]*) ;; *)
    [ "$exp" -gt $(($(date +%s) + 60)) ] \
      || die "the Render CLI token in $cli_yaml has expired; run 'render login' or set RENDER_API_KEY" ;;
  esac
fi
owner=${owner:-$(yaml_get workspace || true)}
[ -n "$owner" ] || die "pass --owner tea-... (no workspace in $cli_yaml)"

api() { # METHOD PATH [JSON]
  if [ $# -ge 3 ]; then
    curl -fsS -X "$1" -H "Authorization: Bearer $key" -H 'Content-Type: application/json' \
      "https://api.render.com/v1$2" -d "$3"
  else
    curl -fsS -X "$1" -H "Authorization: Bearer $key" "https://api.render.com/v1$2"
  fi
}

case $region in
  virginia) short=va ;; oregon) short=or ;; ohio) short=oh ;;
  frankfurt) short=fra ;; singapore) short=sg ;; *) short=$region ;;
esac

# Every rex-* service name in the workspace. The API key can see other workspaces too, so
# filter by ownerId.
names= cursor=
while :; do
  page=$(api GET "/services?ownerId=$owner&limit=100${cursor:+&cursor=$cursor}") \
    || die "could not list services in $owner"
  names="$names
$(printf '%s' "$page" | jq -r '.[].service.name')"
  [ "$(printf '%s' "$page" | jq length)" -eq 100 ] || break
  cursor=$(printf '%s' "$page" | jq -r '.[-1].cursor')
done
if [ -z "$name" ]; then
  n=1
  while printf '%s\n' "$names" | grep -qx "rex-$short-$n"; do n=$((n + 1)); done
  name=rex-$short-$n
elif printf '%s\n' "$names" | grep -qx "$name"; then
  die "a service named $name already exists"
fi

# Fetch first, then parse: in a pipe, a failed request would look like "no such group".
# URL-encode the name, then accept only an exact name match, and only one: linking the
# wrong group would hand the new worker someone else's secrets.
group_q=$(jq -rn --arg g "$group" '$g|@uri')
# Collect matches from every page, so a duplicate on a later page is still caught. Each is
# "ID ENVIRONMENT", with no ENVIRONMENT if the group isn't in a project.
ids= cursor=
while :; do
  page=$(api GET "/env-groups?ownerId=$owner&name=$group_q&limit=100${cursor:+&cursor=$cursor}") \
    || die "could not look up env group $group in $owner"
  found=$(printf '%s' "$page" | jq -r --arg g "$group" '.[] | (.envGroup // .) | select(.name == $g) | "\(.id) \(.environmentId // "")"') \
    || die "could not parse the env group lookup"
  ids="$ids${found:+$found
}"
  [ "$(printf '%s' "$page" | jq length)" -eq 100 ] || break
  cursor=$(printf '%s' "$page" | jq -r '.[-1].cursor')
done
matches=$(printf '%s' "$ids" | grep -c . || true)
[ "$matches" -le 1 ] || die "$matches env groups named $group in $owner; rename or delete the extras"
match=$(printf '%s' "$ids" | head -1)
group_id=${match%% *} env_id=${match#* }
if [ -z "$group_id" ]; then
  [ -n "$dry" ] || die "env group $group not found in $owner; create it first (see README)"
  group_id="missing: create it before a real run"
fi

# A group in a project environment can only be linked to services in that same environment, so
# create the worker there.
body=$(jq -n --arg env "$env_id" --arg name "$name" --arg owner "$owner" --arg repo "$repo" --arg branch "$branch" \
  --arg region "$region" --arg plan "$plan" --argjson disk "$disk" '{
    type: "background_worker", name: $name, ownerId: $owner,
    repo: $repo, branch: $branch, autoDeploy: "yes",
    envVars: [{key: "REX_REQUIRE_AUTHKEY", value: "1"}],
    serviceDetails: {
      runtime: "docker", region: $region, plan: $plan,
      envSpecificDetails: {dockerfilePath: "./Dockerfile", dockerContext: "."},
      disk: {name: "rex-data", mountPath: "/data", sizeGB: $disk}
    }
  } + (if $env == "" then {} else {environmentId: $env} end)')

echo "name:   $name"
echo "owner:  $owner"
echo "region: $region  plan: $plan  disk: ${disk} GB"
echo "group:  $group ($group_id)"
[ -z "$env_id" ] || echo "env:    $env_id (the group's project environment)"
[ -z "$dry" ] || { echo "(dry run: nothing created)"; exit 0; }

created=$(api POST /services "$body")
id=$(printf '%s' "$created" | jq -r '.service.id')
first=$(printf '%s' "$created" | jq -r '.deployId // empty')
echo "created $id"

# The create call starts a deploy before the env group is linked. REX_REQUIRE_AUTHKEY=1
# makes that deploy wait (rex-boot) instead of starting rex without TS_AUTHKEY, so losing
# the race to cancel it is harmless. If linking fails, suspend the worker so it can't run
# half-configured.
if ! api POST "/env-groups/$group_id/services/$id" '{}' >/dev/null; then
  api POST "/services/$id/suspend" '{}' >/dev/null \
    || die "linking $group failed, and suspending $id failed too; suspend or delete it in the Render Dashboard"
  die "linking $group failed; suspended $id (fix it, then link the group and resume)"
fi
if [ -n "$first" ]; then
  api POST "/services/$id/deploys/$first/cancel" '{}' >/dev/null 2>&1 \
    || echo "could not cancel the first deploy $first (it will wait for TS_AUTHKEY)"
fi
deploy=$(api POST "/services/$id/deploys" '{}' | jq -r '.id // empty')
[ -n "$deploy" ] || die "linked $group, but starting a deploy failed; deploy $id from the dashboard"
echo "linked $group and started deploy $deploy"
echo "dashboard: https://dashboard.render.com/worker/$id"
echo "when it's up: rex -S $name.<your-tailnet>.ts.net ls"
