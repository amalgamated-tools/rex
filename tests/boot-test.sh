#!/bin/bash
# Docker-based checks for rex-boot. Run from the repo root on a machine with Docker:
#   tests/boot-test.sh
# Builds the image, then runs it against throwaway volumes and fake overlay repos.
set -u
img=rex-boot-test fails=0
docker build -q -t "$img" . >/dev/null || { echo "build failed"; exit 1; }
work=$(mktemp -d); trap 'rm -rf "$work"; docker volume rm -f rbt-a rbt-b >/dev/null 2>&1' EXIT
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
mkrepo() { # DIR BOOT_SH_BODY
  mkdir -p "$1" && printf '#!/bin/sh\n%s\n' "$2" > "$1/boot.sh" && chmod +x "$1/boot.sh"
  git -C "$1" init -q -b main && git -C "$1" add -A \
    && git -C "$1" -c user.name=t -c user.email=t@t commit -qm init
}
run() { docker run --rm -v "$work:/src:ro" "$@"; }

# Links and the Claude Code version store.
out=$(run -v rbt-a:/data -e RENDER_SERVICE_NAME=rex-va-9 "$img" sh -lc \
  'echo "host=$REX_TAILSCALE_HOSTNAME"; readlink ~/.config/gh; claude --version')
check "hostname defaults to the service name" '[[ $out == *host=rex-va-9* ]]'
check "gh config links to the disk" '[[ $out == */data/.config/gh* ]]'
check "claude runs from the store" '[[ $out == *"(Claude Code)"* ]]'

# Overlay that ignores SIGTERM: the hard deadline still lets the command run.
mkrepo "$work/stubborn" "trap '' TERM; echo ran > /data/stubborn-ran; sleep 1000"
start=$(date +%s)
out=$(run -v rbt-b:/data -e REX_OVERLAY_REPO=/src/stubborn --entrypoint sh "$img" \
  -c 'sed -i "s/timeout -k 10 300 /timeout -k 2 3 /" /usr/local/bin/rex-boot; rex-boot sh -c "echo cmd-ran"' 2>&1)
check "SIGTERM-ignoring overlay can't block the command" '[[ $out == *cmd-ran* ]] && (( $(date +%s) - start < 60 ))'

# Changing REX_OVERLAY_REPO replaces the checkout and never runs the old boot.sh.
mkrepo "$work/one" 'echo one >> /data/overlay-runs'
mkrepo "$work/two" 'echo two >> /data/overlay-runs'
run -v rbt-b:/data -e REX_OVERLAY_REPO=/src/one "$img" true 2>/dev/null
run -v rbt-b:/data -e REX_OVERLAY_REPO=/src/two "$img" true 2>/dev/null
run -v rbt-b:/data -e REX_OVERLAY_REPO=/src/missing "$img" true 2>/dev/null
out=$(run -v rbt-b:/data "$img" sh -c 'tr "\n" " " </data/overlay-runs; ls -d /data/overlay 2>&1')
check "a changed overlay repo replaces the checkout and runs the new one" '[[ $out == "one two "* ]]'
check "a failed clone of a new repo runs no overlay" '[[ $out == *"No such file"* ]]'

# REX_REQUIRE_AUTHKEY gate: waits with no key and no identity; runs once a key is set.
out=$(timeout 15 docker run --rm -v rbt-a:/data -e REX_REQUIRE_AUTHKEY=1 "$img" sh -c 'echo started' 2>&1)
check "gate waits without TS_AUTHKEY" '[[ $out != *started* && $out == *"waiting for a deploy"* ]]'
out=$(run -v rbt-a:/data -e REX_REQUIRE_AUTHKEY=1 -e TS_AUTHKEY=x "$img" sh -c 'echo started')
check "gate opens with TS_AUTHKEY" '[[ $out == *started* ]]'

# Claude link: if adopting the image's version fails, keep the working link.
out=$(run -v rbt-a:/data "$img" sh -c '
  touch /data/opt/claude-code/versions/999.0.0   # newer, but not executable
  rex-boot --links-only 2>/dev/null; claude --version' 2>&1)
check "claude link skips a non-executable newest version" '[[ $out == *"(Claude Code)"* ]]'

echo "$fails failure(s)"
exit $((fails > 0))
