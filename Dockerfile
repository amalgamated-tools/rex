FROM alpine:3.22

# The rex version is pinned so builds are reproducible. .github/workflows/update-rex.yml
# bumps REX_VERSION daily to the newest build on REX_CHANNEL and commits it, which makes
# Render redeploy. The snapshot channel only keeps its last ~20 builds (a few days), so an
# old pin stops resolving; let the workflow keep it current.
ARG REX_CHANNEL=snapshot
ARG REX_VERSION=1.0.2_alpha3443-r0
# Name of the key that signs the apk packages. apk only trusts a signature when the key is
# saved under exactly this name. The workflow checks it against APK_KEY_NAME in install.sh.
ARG REX_APK_KEY="hello@superlogical.com-33cd23a8.rsa.pub"

# Install rex from the superlogical apk repo, plus tini to reap orphaned child processes
# (rex spawns shells) and a few basics for interactive use.
RUN wget -O "/etc/apk/keys/${REX_APK_KEY}" "https://pkgs.superlogical.com/rex/keys/${REX_APK_KEY}" \
 && mkdir -p /etc/apk/repositories.d \
 && echo "https://pkgs.superlogical.com/rex/apk/${REX_CHANNEL}" > /etc/apk/repositories.d/rex.list \
 && apk add --no-cache "rex=${REX_VERSION}" tini bash ca-certificates \
 && rex version

# Claude Code, via the native installer. On musl (Alpine) it needs libgcc, libstdc++ and a
# system ripgrep (USE_BUILTIN_RIPGREP=0). The installer puts the binary under /root/.local;
# the /usr/local/bin symlink keeps it on PATH for login shells, because Alpine's
# /etc/profile resets PATH. Config and login live on the disk (CLAUDE_CONFIG_DIR). At each
# start rex-boot moves this version into /data/opt/claude-code and links the newest one
# there, so `claude update` survives redeploys too.
ENV USE_BUILTIN_RIPGREP=0 \
    CLAUDE_CONFIG_DIR=/data/claude
RUN apk add --no-cache curl git libgcc libstdc++ ripgrep \
 && curl -fsSL https://claude.ai/install.sh | bash \
 && ln -sf /root/.local/bin/claude /usr/local/bin/claude \
 && claude --version

# Tools for interactive sessions. Their config and logins live on the disk: rex-boot links
# ~/.config/gh, ~/.render, mise's dirs and the rest to /data at every start.
# mise comes from its release, because Alpine's package is too old to pick the right
# prebuilt Python. Bump these pins by hand.
ARG RENDER_CLI_VERSION=2.44.0
ARG MISE_VERSION=2026.12.9
RUN apk add --no-cache github-cli nano jq openssh-client util-linux coreutils \
 && case "$(apk --print-arch)" in \
      x86_64) mise_arch=x64 cli_arch=amd64 ;; \
      aarch64) mise_arch=arm64 cli_arch=arm64 ;; \
      *) echo "unsupported architecture: $(apk --print-arch)" >&2; exit 1 ;; \
    esac \
 && wget -qO /usr/local/bin/mise "https://github.com/jdx/mise/releases/download/v${MISE_VERSION}/mise-v${MISE_VERSION}-linux-${mise_arch}-musl" \
 && chmod 0755 /usr/local/bin/mise \
 && wget -qO /tmp/render.zip "https://github.com/render-oss/cli/releases/download/v${RENDER_CLI_VERSION}/cli_${RENDER_CLI_VERSION}_linux_${cli_arch}.zip" \
 && unzip -o -q /tmp/render.zip -d /tmp/render \
 && install -m 0755 /tmp/render/cli_v${RENDER_CLI_VERSION} /usr/local/bin/render \
 && rm -rf /tmp/render /tmp/render.zip \
 && gh --version && mise --version && render --version

# rex-boot links the root filesystem to the disk, runs the optional private overlay
# (REX_OVERLAY_REPO), then starts rex. Don't set a Render dockerCommand: it replaces the
# ENTRYPOINT and skips rex-boot.
COPY rootfs/ /
RUN chmod 0755 /usr/local/bin/rex-boot

# Persistent state: saved sessions, the embedded Tailscale node identity, tool configs and
# the Claude Code version store. Mount a Render disk here so nothing is lost on a deploy.
# REX_TAILSCALE_HOSTNAME defaults to the Render service name (rex-boot sets it).
ENV REX_STATE_DIR=/data
VOLUME /data

# Remote access goes through rex's embedded Tailscale node, not a public port.
# Set TS_AUTHKEY to enroll automatically; without it, a login URL is logged.
ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/rex-boot"]
CMD ["sh", "-c", "exec rex server run --tailscale --tailscale-allow-tailnet-members --tailscale-hostname \"$REX_TAILSCALE_HOSTNAME\" --state-dir \"$REX_STATE_DIR\" --log-format json"]
