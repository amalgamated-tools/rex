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
# login (~/.render/cli.yaml), which also gives the default workspace (--owner).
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
key=${RENDER_API_KEY:-$(sed -n '/^api:/,/^[^ ]/s/^ *key: *//p' "$cli_yaml" 2>/dev/null | head -1)}
[ -n "$key" ] || die "set RENDER_API_KEY or run 'render login'"
owner=${owner:-$(yaml_get workspace)}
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
  page=$(api GET "/services?ownerId=$owner&limit=100${cursor:+&cursor=$cursor}")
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

group_id=$(api GET "/env-groups?ownerId=$owner&name=$group" | jq -r '.[0].envGroup.id // .[0].id // empty')
if [ -z "$group_id" ]; then
  [ -n "$dry" ] || die "env group $group not found in $owner; create it first (see README)"
  group_id="missing: create it before a real run"
fi

body=$(jq -n --arg name "$name" --arg owner "$owner" --arg repo "$repo" --arg branch "$branch" \
  --arg region "$region" --arg plan "$plan" --argjson disk "$disk" '{
    type: "background_worker", name: $name, ownerId: $owner,
    repo: $repo, branch: $branch, autoDeploy: "yes",
    serviceDetails: {
      runtime: "docker", region: $region, plan: $plan,
      envSpecificDetails: {dockerfilePath: "./Dockerfile", dockerContext: "."},
      disk: {name: "rex-data", mountPath: "/data", sizeGB: $disk}
    }
  }')

echo "name:   $name"
echo "owner:  $owner"
echo "region: $region  plan: $plan  disk: ${disk} GB"
echo "group:  $group ($group_id)"
[ -z "$dry" ] || { echo "(dry run: nothing created)"; exit 0; }

created=$(api POST /services "$body")
id=$(printf '%s' "$created" | jq -r '.service.id')
first=$(printf '%s' "$created" | jq -r '.deployId // empty')
echo "created $id"

# The create call starts a deploy before the env group is linked, so that deploy would
# boot without TS_AUTHKEY. Link the group, cancel the first deploy, and start a new one.
api POST "/env-groups/$group_id/services/$id" '{}' >/dev/null
[ -z "$first" ] || api POST "/services/$id/deploys/$first/cancel" '{}' >/dev/null 2>&1 || true
api POST "/services/$id/deploys" '{}' >/dev/null
echo "linked $group and started a deploy"
echo "dashboard: https://dashboard.render.com/worker/$id"
echo "when it's up: rex -S $name.<your-tailnet>.ts.net ls"
