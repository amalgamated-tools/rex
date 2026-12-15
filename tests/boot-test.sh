#!/bin/bash
# Docker-based checks for rex-boot. Run from the repo root on a machine with Docker:
#   tests/boot-test.sh
# Builds the image, then runs it against volumes created (and removed) by this run only,
# and against fake overlay repos.
set -u
img=rex-boot-test fails=0 vols=()
docker build -q -t "$img" . >/dev/null || { echo "build failed"; exit 1; }
work=$(mktemp -d) || { echo "failed to create a temporary directory" >&2; exit 1; }
cleanup() { rm -rf "$work"; [ ${#vols[@]} -eq 0 ] || docker volume rm -f "${vols[@]}" >/dev/null 2>&1; }
trap cleanup EXIT
# Runs in this shell (not a $(...) subshell) so vols, and with it the cleanup, sees every volume.
newvol() { local v; v=$(docker volume create) || exit 1; vols+=("$v"); printf -v "$1" '%s' "$v"; }
newvol va; newvol vb; newvol vc; newvol vd; newvol ve; newvol vf; newvol vg; newvol vh; newvol vi
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
mkrepo() { # DIR BOOT_SH_BODY
  mkdir -p "$1" && printf '#!/bin/sh\n%s\n' "$2" > "$1/boot.sh" && chmod +x "$1/boot.sh"
  git -C "$1" init -q -b main && git -C "$1" add -A \
    && git -C "$1" -c user.name=t -c user.email=t@t commit -qm init
}
# Every container run is bounded, so a regression can't hang the suite.
# The fixtures under /src keep the host user's UID, but git runs as root in the image and
# would reject them as "dubious ownership". Trust exactly those fixture repos (git checks
# the .git dir when cloning from a local path), nothing else.
fixtures=(stubborn one two evil envdump mirror/one)
trust=(-e GIT_CONFIG_COUNT=${#fixtures[@]})
for i in "${!fixtures[@]}"; do
  trust+=(-e "GIT_CONFIG_KEY_$i=safe.directory" -e "GIT_CONFIG_VALUE_$i=/src/${fixtures[$i]}/.git")
done
run() { timeout -k 5 120 docker run --rm -v "$work:/src:ro" "${trust[@]}" "$@"; }

# Links and the Claude Code version store.
out=$(run -v "$va:/data" -e RENDER_SERVICE_NAME=rex-va-9 "$img" sh -lc \
  'echo "host=$REX_TAILSCALE_HOSTNAME"; readlink ~/.config/gh; claude --version')
check "hostname defaults to the service name" '[[ $out == *host=rex-va-9* ]]'
check "gh config links to the disk" '[[ $out == */data/.config/gh* ]]'
check "claude runs from the store" '[[ $out == *"(Claude Code)"* ]]'

# Overlay that ignores SIGTERM: it runs, and the hard deadline still lets the command run.
# The entrypoint is bypassed so the overlay limit can be shortened to 3s (+2s kill grace).
mkrepo "$work/stubborn" "trap '' TERM; echo ran > /data/stubborn-ran; sleep 1000"
start=$(date +%s)
out=$(run -v "$vb:/data" -e REX_OVERLAY_REPO=/src/stubborn --entrypoint sh "$img" -c '
  sed -i "s/timeout -k 10 300 /timeout -k 2 3 /" /usr/local/bin/rex-boot
  rex-boot sh -c "cat /data/stubborn-ran && echo cmd-ran"' 2>&1)
check "SIGTERM-ignoring overlay runs but can't block the command" \
  '[[ $out == *ran*cmd-ran* ]] && (( $(date +%s) - start < 60 ))'

# Changing REX_OVERLAY_REPO replaces the checkout and never runs the old boot.sh.
mkrepo "$work/one" 'echo one >> /data/overlay-runs'
mkrepo "$work/two" 'echo two >> /data/overlay-runs'
run -v "$vb:/data" -e REX_OVERLAY_REPO=/src/one "$img" true 2>/dev/null
run -v "$vb:/data" -e REX_OVERLAY_REPO=/src/two "$img" true 2>/dev/null
run -v "$vb:/data" -e REX_OVERLAY_REPO=/src/missing "$img" true 2>/dev/null
out=$(run -v "$vb:/data" "$img" sh -c 'tr "\n" " " </data/overlay-runs; ls -d /data/overlay 2>&1')
check "a changed overlay repo replaces the checkout and runs the new one" '[[ $out == "one two "* ]]'
check "a failed clone of a new repo runs no overlay" '[[ $out == *"No such file"* ]]'

# A stray non-git /data/overlay is moved aside, not run, and the clone isn't nested in it.
out=$(run -v "$vc:/data" -e REX_OVERLAY_REPO=/src/one --entrypoint sh "$img" -c '
  mkdir -p /data/overlay && printf "#!/bin/sh\necho stray >> /data/overlay-runs\n" > /data/overlay/boot.sh
  chmod +x /data/overlay/boot.sh
  rex-boot true 2>/dev/null
  cat /data/overlay-runs; git -C /data/overlay remote get-url origin')
check "a stray overlay dir is not run, and the configured repo is cloned and runs" \
  '[[ $out == $'"'"'one\n/src/one'"'"' ]]'

# A checkout whose branch tracks another remote still pulls only from origin.
# "evil" is a fast-forward of "one", so following it would succeed and run its boot.sh.
git clone -q "$work/one" "$work/evil" && printf '#!/bin/sh\necho evil >> /data/overlay-runs\n' > "$work/evil/boot.sh" \
  && git -C "$work/evil" -c user.name=t -c user.email=t@t commit -qam evil
out=$(run -v "$ve:/data" -e REX_OVERLAY_REPO=/src/one "$img" sh -c '
  git -C /data/overlay remote add evil /src/evil && git -C /data/overlay fetch -q evil \
    && git -C /data/overlay branch -q -u evil/main \
    && git -C /data/overlay rev-parse --abbrev-ref --symbolic-full-name "@{upstream}"' 2>&1)
setup_status=$?
check "overlay fixture tracks evil/main before the next boot" \
  '(( setup_status == 0 )) && [[ ${out##*$'"'"'\n'"'"'} == evil/main ]]'
run -v "$ve:/data" -e REX_OVERLAY_REPO=/src/one "$img" true 2>/dev/null
out=$(run -v "$ve:/data" "$img" sh -c 'tr "\n" " " </data/overlay-runs')
check "pull uses origin even if the branch tracks another remote" '[[ $out == "one one " ]]'

# The token is never sent over plain http. A listener records whatever git sends.
out=$(run --entrypoint sh -e REX_OVERLAY_REPO=http://127.0.0.1:8080/x.git -e REX_OVERLAY_TOKEN=s3cret-token \
  "$img" -c '(nc -l -p 8080 > /tmp/req &); sleep 1
    timeout 20 rex-boot true; sleep 1; echo "--- request:"; cat /tmp/req' 2>&1)
check "the overlay token is not sent over http" \
  '[[ $out == *"--- request:"*"GET /x.git/"* && $out != *Authorization* && $out == *"not sending REX_OVERLAY_TOKEN"* ]]'

# A url.*.insteadOf rewrite to http can't carry the token there either.
out=$(timeout -k 5 60 docker run --rm --entrypoint sh -e REX_OVERLAY_REPO=https://example.invalid/x.git \
  -e REX_OVERLAY_TOKEN=s3cret-token -e GIT_CONFIG_COUNT=1 \
  -e GIT_CONFIG_KEY_0=url.http://127.0.0.1:8080/.insteadOf -e GIT_CONFIG_VALUE_0=https://example.invalid/ \
  "$img" -c ': > /tmp/req; (nc -l -p 8080 > /tmp/req &); sleep 1
    timeout 20 rex-boot sh -c "echo forwarded-ran"; sleep 1; echo "request-bytes=$(wc -c < /tmp/req)"' 2>&1)
# Not vacuous: git must have refused the rewritten http transport, the forwarded command
# must have run, and the listener must have received nothing at all.
check "an insteadOf rewrite to http is refused and gets nothing" \
  '[[ $out == *"transport '"'"'http'"'"' not allowed"* && $out == *forwarded-ran* && $out == *request-bytes=0* ]]'

# The scoped header is still sent to the configured https URL (seen in git's curl trace).
# This one needs github.com, so it only runs with REX_TEST_NETWORK=1.
if [ "${REX_TEST_NETWORK:-}" = 1 ]; then
out=$(timeout -k 5 60 docker run --rm --entrypoint sh -e REX_OVERLAY_REPO=https://github.com/octocat/Hello-World.git \
  -e REX_OVERLAY_TOKEN=dummy -e GIT_TRACE_CURL=/tmp/trace -e GIT_TRACE_REDACT=0 "$img" -c '
    timeout 60 rex-boot true 2>/dev/null; grep -c "Authorization: Basic $(printf x-access-token:dummy | base64)" /tmp/trace')
check "the token header is sent to the configured https URL" '[[ ${out##*$'"'"'\n'"'"'} -ge 1 ]]'
else
  echo "skip the token header is sent to the configured https URL (set REX_TEST_NETWORK=1)"
fi

# The token is gone from the environment: neither boot.sh nor the forwarded command see it.
mkrepo "$work/envdump" 'echo "overlay-token=${REX_OVERLAY_TOKEN:-unset}" > /data/overlay-env'
out=$(run -v "$vc:/data" -e REX_OVERLAY_REPO=/src/envdump -e REX_OVERLAY_TOKEN=s3cret-token "$img" \
  sh -c 'cat /data/overlay-env; echo "command-token=${REX_OVERLAY_TOKEN:-unset}"' 2>/dev/null)
check "boot.sh and the command never see the overlay token" \
  '[[ $out == *overlay-token=unset* && $out == *command-token=unset* && $out != *s3cret* ]]'

# An scp-style remote is used as given, over ssh, and gets no token.
out=$(run --entrypoint sh -e REX_OVERLAY_REPO=git@example.com:owner/repo.git -e REX_OVERLAY_TOKEN=s3cret-token \
  -e GIT_SSH_COMMAND='sh -c "echo \"\$*\" > /tmp/ssh-args; exit 1" ssh' "$img" -c '
    rex-boot true; cat /tmp/ssh-args' 2>&1)
check "an scp-style remote is cloned as given, without the token" \
  '[[ $out == *"git@example.com"*"owner/repo.git"* && $out == *"not sending REX_OVERLAY_TOKEN"* ]]'

# Moving things aside never deletes them: files in a stray overlay dir survive in a new
# overlay.old.* dir, and pre-existing overlay.old and overlay.tmp siblings are untouched.
out=$(run -v "$vf:/data" -e REX_OVERLAY_REPO=/src/one --entrypoint sh "$img" -c '
  mkdir -p /data/overlay /data/overlay.old /data/overlay.tmp
  echo keep > /data/overlay/keep.txt; echo a > /data/overlay.old/precious; echo b > /data/overlay.tmp/precious
  rex-boot true 2>/dev/null
  cat /data/overlay.old.*/keep.txt /data/overlay.old/precious /data/overlay.tmp/precious
  git -C /data/overlay remote get-url origin; ls -d /data/overlay.tmp.* 2>/dev/null | wc -l')
check "moving aside keeps files and leaves unrelated siblings alone" \
  '[[ $out == $'"'"'keep\na\nb\n/src/one\n0'"'"' ]]'

# A url.*.insteadOf rewrite doesn't make a valid checkout look foreign: two boots, one
# checkout, nothing moved aside. (/src/one is rewritten to its mirror /src/mirror/one.)
mkdir -p "$work/mirror" && git clone -q "$work/one" "$work/mirror/one"
out=$(run -v "$vg:/data" -e REX_OVERLAY_REPO=/src/one --entrypoint sh "$img" -c '
  git config --global url./src/mirror/.insteadOf /src/
  rex-boot true 2>/dev/null; rex-boot true 2>/dev/null
  tr "\n" " " </data/overlay-runs; ls -d /data/overlay.old.* 2>/dev/null | wc -l')
check "an insteadOf rewrite doesn't move a valid checkout aside" '[[ $out == "one one 0" ]]'

# An origin with two URLs (another repo first, the configured one last) is displaced, not
# pulled: a fetch would use the first URL.
out=$(run -v "$vi:/data" -e REX_OVERLAY_REPO=/src/one --entrypoint sh "$img" -c '
  rex-boot true 2>/dev/null
  git -C /data/overlay config remote.origin.url /src/evil
  git -C /data/overlay config --add remote.origin.url /src/one
  rex-boot true 2>/dev/null
  tr "\n" " " </data/overlay-runs; ls -d /data/overlay.old.* | wc -l; git -C /data/overlay config --get-all remote.origin.url')
check "an origin with two URLs is displaced, not pulled" \
  '[[ $out == "one one 1"$'"'"'\n'"'"'"/src/one" ]]'

# REX_REQUIRE_AUTHKEY gate: waits with no key and no identity; runs once a key is set.
out=$(timeout 15 docker run --rm -v "$va:/data" -e REX_REQUIRE_AUTHKEY=1 "$img" sh -c 'echo started' 2>&1)
check "gate waits without TS_AUTHKEY" '[[ $out != *started* && $out == *"waiting for a deploy"* ]]'
out=$(run -v "$va:/data" -e REX_REQUIRE_AUTHKEY=1 -e TS_AUTHKEY=x "$img" sh -c 'echo started')
check "gate opens with TS_AUTHKEY" '[[ $out == *started* ]]'

# Claude link: a non-executable newest version in the store is skipped.
out=$(run -v "$va:/data" "$img" sh -c '
  touch /data/opt/claude-code/versions/999.0.0
  rex-boot --links-only 2>/dev/null; claude --version' 2>&1)
check "claude link skips a non-executable newest version" '[[ $out == *"(Claude Code)"* ]]'

# A directory named like a newer version is ignored, and a valid persisted update below an
# invalid (non-executable) highest version is still chosen.
out=$(run -v "$va:/data" "$img" sh -c '
  rm -f /data/opt/claude-code/versions/999.0.0
  mkdir -p /data/opt/claude-code/versions/1000.0.0
  printf "#!/bin/sh\necho persisted-update\n" > /data/opt/claude-code/versions/500.0.0
  chmod +x /data/opt/claude-code/versions/500.0.0
  touch /data/opt/claude-code/versions/900.0.0
  rex-boot --links-only 2>/dev/null; claude; readlink ~/.local/bin/claude' 2>&1)
check "claude picks the newest runnable version file" \
  '[[ $out == *persisted-update* && $out == */versions/500.0.0 ]]'

# Failed adoption on a fresh disk: a directory sits where the image's version file must go,
# and the store also holds a newer runnable version. The image's directory and a working
# claude must survive.
out=$(run -v "$vd:/data" --entrypoint sh "$img" -c '
  v=$(ls /root/.local/share/claude/versions)
  mkdir -p "/data/opt/claude-code/versions/$v"
  printf "#!/bin/sh\necho fake\n" > /data/opt/claude-code/versions/999.0.0
  chmod +x /data/opt/claude-code/versions/999.0.0
  rex-boot --links-only 2>/dev/null
  [ -d /root/.local/share/claude ] && [ ! -L /root/.local/share/claude ] && echo image-dir-kept
  claude --version')
check "failed adoption keeps the image's claude" \
  '[[ $out == *image-dir-kept* && $out == *"(Claude Code)"* ]]'

# A copy that fails partway (a 1 MB store fills up) leaves no partial file behind, and the
# image's claude still works.
out=$(timeout -k 5 120 docker run --rm -v "$vh:/data" --mount type=tmpfs,destination=/data/opt/claude-code,tmpfs-size=1m \
  --entrypoint sh "$img" -c '
  rex-boot --links-only 2>/dev/null
  ls -A /data/opt/claude-code/versions | wc -l
  [ -d /root/.local/share/claude ] && [ ! -L /root/.local/share/claude ] && echo image-dir-kept
  claude --version')
check "a failed copy leaves no partial version" \
  '[[ ${out%%$'"'"'\n'"'"'*} == 0 && $out == *image-dir-kept* && $out == *"(Claude Code)"* ]]'

# Same bytes in the store but no exec bit: copied again, and claude still works.
out=$(run -v "$vd:/data" --entrypoint sh "$img" -c '
  rm -rf /data/opt/claude-code; v=$(ls /root/.local/share/claude/versions)
  mkdir -p /data/opt/claude-code/versions
  cp "/root/.local/share/claude/versions/$v" "/data/opt/claude-code/versions/$v"
  chmod -x "/data/opt/claude-code/versions/$v"
  rex-boot --links-only 2>/dev/null
  [ -x "/data/opt/claude-code/versions/$v" ] && echo store-exec
  claude --version')
check "a stored copy without the exec bit is replaced" \
  '[[ $out == *store-exec* && $out == *"(Claude Code)"* ]]'

echo "$fails failure(s)"
exit $((fails > 0))
