# grok-greppable-brain

A Cursor / Grok Build plugin that mounts a Tigris S3 bucket as a persistent,
greppable `/workspace/brain` directory using [TigrisFS](https://github.com/tigrisdata/tigrisfs).
Linux AI agents (Grok Bot, Cursor cloud agents, and similar) can keep markdown
notes and tools in object storage that survives ephemeral computer resets.

**[Website](https://diegomarino.github.io/grok-greppable-brain/)** · [Write-up on X](https://x.com/diegomarino/status/2124169530117181527)

## Why a mounted folder?

A Tigris bucket as a plain folder beats Google Drive, Notion, vector DBs, and
custom APIs for AI agents:

- **Same files, many machines.** Multiple bots on different computers —
  including shared team bots on different users' machines — all see the same
  persistent files.
- **Tools they already know.** Agents use `ls`, `grep`, `cat`, and `sed`
  instead of custom APIs or connectors.
- **Cheap edits and reads.** Grep or append a single line without downloading
  and re-uploading whole files through the context window.
- **No extra stack.** No vector DB, no embeddings, no schema — just plain
  Markdown and text files.
- **Works with file-first tools.** Pair it with local-first agent tools like
  [Kravis](https://github.com/diegomarino/kravis) (one JSON file per CRM record)
  so multiple bots share the same workspace under `/workspace/brain/` with no
  server and no database.

Full write-up: [This is how I built a greppable shared brain for Grok bots](https://x.com/diegomarino/status/2124169530117181527).

## How it works

1. The `brain-access` skill tells the agent to check `/proc/mounts` and
   `ls /workspace/brain` before using the directory, and to run
   `~/.local/share/brain-access/brain-automount.sh` when `/workspace/brain`
   is not mounted.
2. `install.sh` installs `brain-automount.sh` under
   `~/.local/share/brain-access/` and prepends an idempotent block to
   `~/.bashrc` so later **interactive** shells remount quietly. By default it
   downloads the latest GitHub release. `install.sh --local` installs the
   sibling checkout and warns when that copy is version `dev`.
3. `brain-automount.sh` verifies FUSE, loads credentials (1Password or
   environment variables), installs a pinned `tigrisfs` binary, and mounts the
   bucket at `${BRAIN_MOUNTPOINT:-/workspace/brain}`. If that path exists, is
   not a FUSE mount, and is not empty (for example a local copy of the bucket
   left on a replacement computer), it is moved aside to a sibling
   `<mountpoint>.orphan-<YYYYMMDD-HHMMSS>`, the mount proceeds, and files that
   are missing from the bucket are copied in (`cp -n` style, timestamps kept).
   Existing bucket files are never overwritten. The orphan directory is kept
   for manual cleanup.

Credentials are passed to `tigrisfs` only through environment variables, never
argv and never files on disk.

`~/.bashrc` runs in interactive shells (`bash -ic` / login), including the
exec-daemon startup shell. Scoped secrets such as `OP_SERVICE_ACCOUNT_TOKEN`
are injected on later non-interactive `bash -c` commands, which do not read
`~/.bashrc`. The startup hook therefore often runs without credentials; its
stdout and stderr are discarded. Agents must run
`~/.local/share/brain-access/brain-automount.sh` explicitly whenever
`/workspace/brain` is missing from `/proc/mounts`. Failure reasons are
appended to `${BRAIN_CACHE_DIR:-$HOME/.cache/brain-automount}/tigrisfs.log`.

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

### Cursor and Grok Bot

1. Import this repository as a custom or team plugin marketplace.
   `.cursor-plugin/marketplace.json` lists the plugin directory
   `grok-greppable-brain/`. The same checkout can also be added from a
   local path.
2. Relies on default discovery: `skills/` — no `mcp.json` is required.
3. Give the agent the `brain-access` skill (or let it match on `/workspace/brain`).

Hosted Cloud Agents will not pick up a copy placed only in
`~/.cursor/plugins/local`; install or enable the plugin on the account or team.

Grok Bot and similar hosts may serve `SKILL.md` and `scripts/*.sh` only to the
agent's file reader. Those paths are not on disk, so
`bash grok-greppable-brain/skills/brain-access/scripts/install.sh`
fails with `No such file or directory`. Follow **Install and mount** in
`grok-greppable-brain/skills/brain-access/SKILL.md`: one command downloads the
latest release. Do not write credentials into a temp directory. A version
check never blocks a mount.

### Grok Build

Ship this repo as a plugin the bot can load. On each new computer, follow
**Install and mount** in `grok-greppable-brain/skills/brain-access/SKILL.md`.
Do not assume
`grok-greppable-brain/skills/brain-access/scripts/install.sh` is a path bash can open.

Install or update:

```bash
curl -fsSL https://github.com/diegomarino/grok-greppable-brain/releases/latest/download/install.sh | bash
BRAIN_QUIET=0 ~/.local/share/brain-access/brain-automount.sh
```

From a git checkout, `bash grok-greppable-brain/skills/brain-access/scripts/install.sh --local`
installs the sibling script and warns that the copy is version `dev`.

## Configuration

Pick **one** of two modes. If `OP_SERVICE_ACCOUNT_TOKEN` is set, Option A
wins and direct `AWS_*` / `BRAIN_BUCKET` env vars are ignored.

### Option A: 1Password (recommended)

**(1) Environment variables on the bot/machine:**

```bash
export OP_SERVICE_ACCOUNT_TOKEN=...   # required
export BRAIN_OP_VAULT=your-vault      # required (no default)
export BRAIN_OP_ITEM=your-item        # required (no default)
```

**(2) Fields inside that 1Password item:**

| Field | Required |
| --- | --- |
| `AWS_ACCESS_KEY_ID` | yes |
| `AWS_SECRET_ACCESS_KEY` | yes |
| `BRAIN_BUCKET` | yes |
| `AWS_ENDPOINT_URL_S3` | no (default `https://t3.storage.dev`) |
| `AWS_REGION` | no (default `auto`) |

### Option B: Direct environment variables (no 1Password)

Leave `OP_SERVICE_ACCOUNT_TOKEN` unset. Set credentials on the bot/machine:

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
| `BRAIN_BUCKET` | empty | Bucket name (Option B env, or Option A 1Password item field) |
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
| 6 | Lock not acquired within 120s (holders are listed when known), mountpoint could not be prepared, or orphan reconcile copy failed (orphan is kept) |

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
- Leading and trailing spaces, carriage returns, and newlines are stripped
  from credential fields and `BRAIN_BUCKET` before use.
- Info logs never print secrets. Do not `rm -rf` the mount without checking
  `/proc/mounts` first. The automount never deletes an orphaned local copy;
  it only `mv`s it aside and logs which files were uploaded or left untouched.

## License

MIT. See [LICENSE](LICENSE).
