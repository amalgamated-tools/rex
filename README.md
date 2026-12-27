# rex on Render

Run a [rex](https://www.superlogical.com/rex/docs/installation) server on [Render](https://render.com). You reach it over your [Tailscale](https://tailscale.com) tailnet, and it has no public port.

[![Deploy to Render](https://render.com/images/deploy-to-render-button.svg)](https://render.com/deploy?repo=https://github.com/amalgamated-tools/rex)

## How it works

- The image is Alpine Linux with rex installed from the superlogical apk repository. The rex version is pinned in the `Dockerfile` (`ARG REX_VERSION`).
- A GitHub workflow ([`update-rex.yml`](.github/workflows/update-rex.yml)) runs every day at 09:00 UTC. It finds the newest rex build on the channel, test-builds the image, and commits the new pin to `main`. Render then redeploys. See [Updates](#updates).
- It runs `rex server run --tailscale`, so rex starts its own embedded Tailscale node. No `tailscaled` sidecar is needed.
- On Render it is a **background worker**. Nothing listens on a public URL. Only devices on your tailnet can connect, and Tailscale tells rex who each caller is.
- A persistent disk at `/data` stores the saved sessions and the Tailscale node identity. Redeploys and restarts come back as the same node with the same sessions.
- Only `/data` survives a restart, so the entrypoint, [`rex-boot`](rootfs/usr/local/bin/rex-boot), links tool configs and logins there at every start. See [Persistence](#persistence).

### Why Tailscale and not a public port?

rex is a terminal multiplexer, so a connection to it is a shell. Over plain HTTP, rex can't tell who is calling. It refuses to start that way unless you pass `--allow-anonymous`, which gives **every** caller full access. On a public `onrender.com` URL, that would be a root shell for anyone who finds it. Tailscale gives each caller an identity and keeps the server off the public internet.

## Deploy

1. **Create a Tailscale auth key** in the Tailscale admin console under Settings → Keys. Recommended settings:
   - **Not ephemeral.** An ephemeral node is deleted soon after it goes offline, and that happens on every deploy. The identity saved on the disk would then point at a deleted node.
   - **Tagged**, for example `tag:rex`. Tagged nodes have key expiry turned off, and tags let you limit who can reach rex with ACLs. A tagged node has no owner, so the image runs rex with `--tailscale-allow-tailnet-members`: **any tailnet member your ACLs allow to reach the node gets a root shell.** Write an ACL that limits `tag:rex` to the people who should have it.
   - **Reusable**, so the server can enroll again if the disk is ever lost. Use a one-time key if you would rather not keep a reusable secret around.
   - **Pre-approved**, if your tailnet requires device approval.
2. **Turn on MagicDNS and HTTPS Certificates** in the Tailscale admin console under DNS. rex serves its API over HTTPS on the tailnet and needs a certificate.
3. **Click "Deploy to Render"** above and paste the key when Render asks for `TS_AUTHKEY`. Leave `REX_OVERLAY_REPO` and `REX_OVERLAY_TOKEN` empty unless you use an [overlay](#private-overlay).

The Blueprint creates `rex-va-1` in virginia on the `pro` plan with a 20 GB disk. Claude Code wants more memory than `starter` has, and the Claude Code version store alone takes about 1 GB of disk.

### Upgrading a deploy from the old Blueprint

The old Blueprint named the service `rex`, used the default region, the `starter` plan and a 1 GB disk. This Blueprint names it `rex-va-1`, in virginia. A Blueprint treats a new name as a new service, and Render can't move a service or its disk to another region. So when a synced Blueprint picks up this change, it creates a separate `rex-va-1` with an empty disk. The old worker keeps running, and its sessions and Tailscale identity don't move over.

The old Blueprint set `REX_TAILSCALE_HOSTNAME=rex-render` on the service. That setting stays, so an existing worker keeps its tailnet name. A local `docker run` that never set the variable is the exception: it now comes up as `rex` instead of `rex-render`, so pass `-e REX_TAILSCALE_HOSTNAME=rex-render` to keep the old name.

To keep the old worker, turn off auto-sync for its Blueprint (or delete the Blueprint but keep the service) before you pull in this change. It still benefits from the new image after a redeploy: it is just named `rex`. To adopt the new name, rename the Render service, then remove the old `REX_TAILSCALE_HOSTNAME=rex-render` variable (or set it to the new name), and restart it; see renaming below. The variable takes precedence over the service name. To replace it instead, delete the old service and its Blueprint, then deploy this one or run `scripts/new-instance.sh`. The new node enrolls again with `TS_AUTHKEY`.

### More instances

Name instances `rex-<region>-<n>`. The service name is also the tailnet hostname.

First, create an environment group named `rex-shared` once in the Render Dashboard. Set `TS_AUTHKEY` in it, plus `REX_OVERLAY_REPO` and `REX_OVERLAY_TOKEN` if you use an overlay. The Blueprint can't create this group for you, because Render ignores `sync: false` values inside Blueprint env groups and would leave the secrets out.

Then create the next instance with:

```sh
scripts/new-instance.sh --dry-run      # shows the name it would use, e.g. rex-va-2
scripts/new-instance.sh                # --region, --plan, --disk and --name override the defaults
```

The script uses your `render login` (or `RENDER_API_KEY`). It creates the worker with a disk, links the `rex-shared` env group, and deploys. If the group belongs to a project environment, the worker is created in that environment, because Render only links the two within the same one. Every instance shares one `TS_AUTHKEY`, so make it reusable.

Creating the service starts a deploy before the env group is linked. The script sets `REX_REQUIRE_AUTHKEY=1` on the service, so that first deploy waits instead of starting rex without `TS_AUTHKEY`. While it waits, it logs `waiting for a deploy with TS_AUTHKEY`. A node that already has a saved identity starts normally. If linking the group fails, the script suspends the worker.

To rename an instance, rename the Render service (or set `REX_TAILSCALE_HOSTNAME`) and restart it. rex sends the hostname at every start, so the node keeps its identity and only its name changes. This works unless someone renamed the node by hand in the Tailscale admin console. rex requests a new certificate for the new name, and you'll need to update the endpoint in `rex hosts`.

On a fresh Blueprint deployment, if you leave `TS_AUTHKEY` empty, the service logs print a `https://login.tailscale.com/a/...` link. Open it to sign the node in yourself. Workers created by `scripts/new-instance.sh` don't do this. They set `REX_REQUIRE_AUTHKEY=1`, so until they have a saved identity they wait for `TS_AUTHKEY` and print no link.

## Connect

When the node is up, the logs show:

```
tailnet https listener ready  url=https://rex-va-1.<your-tailnet>.ts.net
```

Connect with the **full** MagicDNS name. The certificate is issued for that name only, so the short name `rex-va-1` fails TLS verification.

```sh
rex -S rex-va-1.<your-tailnet>.ts.net ls
```

Save it as a host so you can use a short label:

```sh
rex hosts add va-1 rex-va-1.<your-tailnet>.ts.net
rex -S va-1 new
```

## Configuration

| Variable | Default | Purpose |
| --- | --- | --- |
| `TS_AUTHKEY` | *(none)* | Tailscale auth key used to enroll the node the first time. |
| `REX_TAILSCALE_HOSTNAME` | the Render service name | Device name on your tailnet. |
| `REX_OVERLAY_REPO` | *(none)* | Private repo (`owner/name` on GitHub, or any git URL) that `rex-boot` clones to `/data/overlay` and runs `boot.sh` from. See [Private overlay](#private-overlay). |
| `REX_OVERLAY_TOKEN` | *(none)* | Read-only GitHub token for `REX_OVERLAY_REPO`. It is sent as an HTTP header, only to `https://` URLs, and never written to disk. rex-boot removes it from the environment that the overlay and rex sessions inherit. That limits accidental exposure, but it doesn't make the token secret from them: everything in the container runs as root, and root can still read it in `/proc/1/environ`. Use a read-only token scoped to the overlay repo. |
| `REX_REQUIRE_AUTHKEY` | *(none)* | When `1`, a node with no saved identity waits for `TS_AUTHKEY` instead of starting. `scripts/new-instance.sh` sets it. |
| `REX_STATE_DIR` | `/data` | Where rex keeps sessions and the Tailscale state. Keep this on the disk. |

The image includes [Claude Code](https://claude.com/claude-code), `gh`, the Render CLI, `mise`, `nano` and `jq`. Run `claude`, `gh auth login` and `render login` once in a session. The logins are kept on the disk.

To add more tools, add them to the `apk add` line in the `Dockerfile`, install them with `mise`, or put binaries in `/data/bin` (it's on `PATH`).

## Persistence

`rex-boot` runs at every container start, before rex. It never stops rex from starting: a step that fails is logged and skipped.

| On the root filesystem | Kept on the disk at |
| --- | --- |
| `~/.config/gh` | `/data/.config/gh` |
| `~/.render` | `/data/.render` |
| `~/.config/mise`, `~/.local/share/mise` | `/data/mise/config`, `/data/mise` |
| `~/.copilot`, `~/.cache/copilot` | `/data/copilot/home`, `/data/copilot/cache` |
| `~/.config/rex` | `/data/.config/rex` |
| Claude Code versions (`~/.local/share/claude`) | `/data/opt/claude-code` |
| Claude Code config and login | `/data/claude` (`CLAUDE_CONFIG_DIR`) |

At every start, rex-boot moves the Claude Code version from the image into the store and points `~/.local/bin/claude` at the newest version there. That way `claude update` survives a redeploy. `/etc/profile.d/rex.sh` puts `~/.local/bin`, `/data/bin` and the mise shims on `PATH` for login shells.

**Don't set a Docker command on the Render service.** A Render `dockerCommand` replaces the image's `ENTRYPOINT`, so rex-boot would not run.

To run the link step again from inside a session, for example from a Claude Code `SessionStart` hook, run `rex-boot --links-only`. To pull and run the overlay as well, run `rex-boot --overlay`. Sessions don't inherit `REX_OVERLAY_TOKEN`, so a private https overlay that needs the token can't be pulled this way: the pull fails and the existing checkout runs. To refresh it, restart the service, or supply credentials some other way.

### Private overlay

Keep personal setup in a private repo, such as dotfiles, Claude Code settings and skills, or internal tools, and point `REX_OVERLAY_REPO` at it. At every start, rex-boot clones or fast-forwards it into `/data/overlay` and runs `/data/overlay/boot.sh`. The overlay runs:

- with `REX_DATA` set to the disk path
- with a 5-minute limit, so long jobs should run in the background
- every time the container starts, so it must be safe to run again.

If the pull fails, rex-boot keeps the last checkout. Use a fine-grained token that can only read that one repo.

## Updates

The `Dockerfile` pins these build arguments:

| Argument | Purpose |
| --- | --- |
| `REX_CHANNEL` | Release channel: `snapshot` (every change), `preview` or `stable`. |
| `REX_VERSION` | Exact apk version of rex, for example `0.0.1793899293-r0`. |
| `REX_APK_KEY` | File name of the key that signs the packages. |

The [`update-rex.yml`](.github/workflows/update-rex.yml) workflow keeps `REX_VERSION` current. It runs every day at 09:00 UTC, and you can also start it by hand from the Actions tab. Each run:

1. Reads `APK_KEY_NAME` from the official [`install.sh`](https://pkgs.superlogical.com/rex/install.sh). If it no longer matches `REX_APK_KEY`, the run stops so you can review the change.
2. Finds the newest `rex` in the channel's package index.
3. If that is newer than the pin, it updates the `Dockerfile`, builds the image, checks that the server starts, and commits to `main`.

Things to know:

- **The workflow commits straight to `main`.** The snapshot channel keeps only its last ~20 builds, which is a few days' worth. A pin that sits unmerged in a PR soon points at a version that no longer exists, and any redeploy of `main` would then fail.
- **Each update is a redeploy**, and a redeploy stops the programs running inside rex sessions. That's why the workflow runs once a day at a quiet hour. To change the time, edit its `cron` line.
- To roll back, revert the update commit. This only works while the older version is still in the channel's index.

## Notes and troubleshooting

- **`Authkey is set; but state is NoState. Ignoring authkey`** is normal after the first deploy. rex found the saved identity on the disk and reused it. Set `TSNET_FORCE_LOGIN=1` only when you want to enroll a new node on purpose.
- **`tailnet https certificate request failed ... status: invalid`** or **`... NXDOMAIN looking up TXT for _acme-challenge...`** can happen on a brand-new node while its DNS name is still settling. Check that HTTPS Certificates is on, then restart the service once. Don't restart over and over: Let's Encrypt limits how many certificates one hostname can get per week.
- **`owner-only access admits nobody because a tagged node has no owner`**, followed by `403` responses, means rex is running without `--tailscale-allow-tailnet-members`. The `Dockerfile` passes that flag. Keep it if you change the `CMD`.
- **The container runs as root**, so every shell you open in rex is a root shell inside the container.
- **A redeploy stops running programs.** Saved sessions come back after a restart, but the processes inside them don't survive one.

## Tests

```sh
tests/boot-test.sh          # builds the image and checks rex-boot in containers (needs Docker)
                            # REX_TEST_NETWORK=1 adds a check that needs github.com
tests/new-instance-test.sh  # checks scripts/new-instance.sh against a fake Render API (needs jq)
```

## Run locally

```sh
docker build -t rex .
docker run --rm -e TS_AUTHKEY=tskey-auth-... -e REX_TAILSCALE_HOSTNAME=rex-local -v rex-data:/data rex
```
