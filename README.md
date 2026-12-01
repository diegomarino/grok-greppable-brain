# grok-greppable-brain

A Cursor / Grok Build plugin that mounts a Tigris S3 bucket as a persistent,
greppable `/workspace/brain` directory using [TigrisFS](https://github.com/tigrisdata/tigrisfs).
Linux AI agents (Grok Bot, Cursor cloud agents, and similar) can keep markdown
notes and tools in object storage that survives ephemeral computer resets.

## How it works

1. The `brain-access` skill tells the agent to check `/proc/mounts` and
   `ls /workspace/brain` before using the directory.
2. `scripts/install.sh` installs `brain-automount.sh` under
   `~/.local/share/brain-access/` and prepends an idempotent block to
   `~/.bashrc` so later **interactive** shells remount quietly.
3. `brain-automount.sh` verifies FUSE, loads credentials (1Password or
   environment variables), installs a pinned `tigrisfs` binary, and mounts the
   bucket at `${BRAIN_MOUNTPOINT:-/workspace/brain}`.

Credentials are passed to `tigrisfs` only through environment variables, never
argv and never files on disk.

`~/.bashrc` runs in interactive shells (`bash -ic`), not in non-interactive
`bash -c`. Agents should still run `~/.local/share/brain-access/brain-automount.sh`
explicitly at the start of a turn if the mount may be missing.

Hosted Cursor Cloud Agents load **account and team plugins**. They do not load
`~/.cursor/plugins/local`.

## Prerequisites

- Linux with FUSE (`/dev/fuse` read-write, `fusermount3` or `fusermount`)
- A Tigris (or S3-compatible) bucket and access key
- Network access to GitHub releases (tigrisfs) and, in 1Password mode, to
  1Password and the `op` CLI download CDN
- Optional: to let other local users see the mount, set `BRAIN_ALLOW_OTHER=1`
  **and** have `user_allow_other` in `/etc/fuse.conf`. The fuse.conf flag only
  permits the option; this plugin never passes `-o allow_other` unless you
  opt in.

A FUSE mount requires a shell. Slack and other shell-less surfaces cannot mount
the bucket; pair those with a read-only MCP server if you need access there.

## Install as a plugin

### Cursor

1. Add this repository as a plugin (local path, GitHub, or the Cursor plugin
   marketplace once published).
2. Relies on default discovery: `skills/` — no `mcp.json` is required.
3. Give the agent the `brain-access` skill (or let it match on `/workspace/brain`).

Hosted Cloud Agents will not pick up a copy placed only in
`~/.cursor/plugins/local`; install or enable the plugin on the account or team.

### Grok Build

Ship this repo as a plugin the bot can load. The skill and scripts travel with
the plugin; the agent should run `skills/brain-access/scripts/install.sh` on
each new computer, then `brain-automount.sh`.

Manual install without a plugin loader:

```bash
bash skills/brain-access/scripts/install.sh
BRAIN_QUIET=0 ~/.local/share/brain-access/brain-automount.sh
```

## Configuration

If `OP_SERVICE_ACCOUNT_TOKEN` is set, 1Password mode is used and ambient
`AWS_*` / `BUCKET_NAME` env vars are cleared (no fallback). `BRAIN_BUCKET` is
still an explicit bucket override. In that mode `BRAIN_OP_VAULT` and
`BRAIN_OP_ITEM` are required (no defaults). Direct AWS env vars are used only
when the token is unset.

### 1Password mode (recommended)

```bash
export OP_SERVICE_ACCOUNT_TOKEN=...   # required
export BRAIN_OP_VAULT=your-vault      # required (no default)
export BRAIN_OP_ITEM=your-item        # required (no default)
export BRAIN_BUCKET=                  # optional; otherwise field BUCKET_NAME
```

The 1Password item must contain fields:

| Field | Required |
| --- | --- |
| `AWS_ACCESS_KEY_ID` | yes |
| `AWS_SECRET_ACCESS_KEY` | yes |
| `AWS_ENDPOINT_URL_S3` | no (default `https://t3.storage.dev`) |
| `AWS_REGION` | no (default `auto`) |
| `BUCKET_NAME` | yes unless `BRAIN_BUCKET` is set |

### Direct environment-variable mode

Skip 1Password when `OP_SERVICE_ACCOUNT_TOKEN` is unset:

```bash
export AWS_ACCESS_KEY_ID=...
export AWS_SECRET_ACCESS_KEY=...
export BRAIN_BUCKET=your-bucket-name
export AWS_ENDPOINT_URL_S3=https://t3.storage.dev   # optional
export AWS_REGION=auto                              # optional
```

## Environment variables

| Variable | Default | Role |
| --- | --- | --- |
| `BRAIN_MOUNTPOINT` | `/workspace/brain` | FUSE mount point |
| `BRAIN_BUCKET` | empty | Bucket name; in 1Password mode falls back to item field `BUCKET_NAME` |
| `BRAIN_OP_VAULT` | empty (required in 1Password mode) | 1Password vault name |
| `BRAIN_OP_ITEM` | empty (required in 1Password mode) | 1Password item name |
| `BRAIN_CACHE_DIR` | `${XDG_CACHE_HOME:-$HOME/.cache}/brain-automount` | Lock file and tigrisfs logs |
| `BRAIN_QUIET` | `0` | `1` suppresses info logs |
| `BRAIN_ALLOW_OTHER` | `0` | `1` passes FUSE `-o allow_other` when `/etc/fuse.conf` has `user_allow_other` |
| `BRAIN_TOOLS_DIR` | `/workspace/.tools` | Pinned `tigrisfs` install prefix (`$BRAIN_TOOLS_DIR/bin/tigrisfs`) |
| `OP_SERVICE_ACCOUNT_TOKEN` | empty | Enables 1Password mode (no AWS env fallback) |
| `AWS_ACCESS_KEY_ID` | — | Access key (direct mode, or filled from 1Password) |
| `AWS_SECRET_ACCESS_KEY` | — | Secret key (direct mode, or filled from 1Password) |
| `AWS_ENDPOINT_URL_S3` | `https://t3.storage.dev` | S3 API endpoint |
| `AWS_REGION` | `auto` | Region sent to tigrisfs |

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Mount is healthy and read-write |
| 2 | Credentials or 1Password missing/invalid |
| 3 | tigrisfs download, verify, or install failed |
| 4 | FUSE device, fusermount, or mount failed |
| 5 | Mounted but the write/read/delete check failed |
| 6 | Lock not acquired or mountpoint could not be prepared |

## Security design

- No account, vault, item, or bucket identifiers are hardcoded in this repo.
- Access keys never appear on process argv and are not written to disk.
- `xtrace` is disabled while credentials are in memory.
- Downloaded `tigrisfs` (v1.2.4) and `op` (v2.42.0) binaries are SHA-256
  verified for `linux/amd64` and `linux/arm64`. An existing `tigrisfs` is
  reused only when `$BRAIN_TOOLS_DIR/bin/tigrisfs.pin` records this version
  and the on-disk digest still matches. An existing `op` is reused only when
  it reports version `2.42.0`, or when `$HOME/.local/bin/op.pin` matches
  that version and digest.
- `-o allow_other` is off unless `BRAIN_ALLOW_OTHER=1`.
- Info logs never print secrets. Do not `rm -rf` the mount without checking
  `/proc/mounts` first.

## License

MIT. See [LICENSE](LICENSE).
