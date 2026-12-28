---
name: brain-access
description: >
  Use before reading or writing /workspace/brain. Check that the TigrisFS FUSE
  mount is present and healthy; if it is missing, install and mount it so the
  persistent greppable brain is available on this ephemeral computer.
---

# Brain access

`/workspace/brain` is a Tigris S3 bucket mounted with TigrisFS. It does not
survive an ephemeral computer reset unless this skill remounts it.

Hosted Cursor Cloud Agents load account and team plugins, not
`~/.cursor/plugins/local`.

## Check

```bash
awk '$2=="/workspace/brain" && $3 ~ /^fuse/' /proc/mounts
ls /workspace/brain
```

If `/workspace/brain` is missing from `/proc/mounts`, or `ls` fails (including
"Transport endpoint is not connected"), run the installed automounter before
any read or write:

```bash
BRAIN_QUIET=0 ~/.local/share/brain-access/brain-automount.sh
```

Do not skip that command because a `~/.bashrc` hook exists. The hook runs in
the exec-daemon's interactive startup shell (`bash -O extglob -ilc` / `bash
-ic`), which does not receive scoped secrets. `OP_SERVICE_ACCOUNT_TOKEN` and
`AWS_*` / `TIGRIS_*` are injected on later non-interactive `bash -c` commands,
which do not read `~/.bashrc`. If the hook ran without credentials, the
failure is in `${BRAIN_CACHE_DIR:-$HOME/.cache/brain-automount}/tigrisfs.log`
(stderr was discarded).

## Install and mount

Install or update with one command:

```bash
curl -fsSL https://github.com/diegomarino/grok-greppable-brain/releases/latest/download/install.sh | bash
```

Downloading `install.sh` and running it with `bash` is the same single step.
It always downloads `brain-automount.sh` from the latest GitHub release, checks
`bash -n` and `--version`, then replaces
`~/.local/share/brain-access/brain-automount.sh` with `mv` in that directory.
A download whose version is `dev`, or whose `--version` fails, is not
installed. The existing automounter and `~/.bashrc` hook are left unchanged.

The command is idempotent. It refreshes the `# >>> brain-access >>>` block at
the **top** of `~/.bashrc`. That hook runs in interactive shells (`bash -ic`
/ login), including the exec-daemon startup shell, which typically has no
scoped secrets. Non-interactive `bash -c` does not read `~/.bashrc` but does
get those secrets. Always mount explicitly when `/workspace/brain` is not in
`/proc/mounts`:

```bash
BRAIN_QUIET=0 ~/.local/share/brain-access/brain-automount.sh
```

The hook treats the mount as healthy only when `/proc/mounts` lists a FUSE
entry for `${BRAIN_MOUNTPOINT:-/workspace/brain}` **and**
`timeout 5 ls` on that path succeeds, so a dead
"Transport endpoint is not connected" mount is remounted.

`install.sh` prints the installed version when it finishes.

Some hosts (including Grok Bot) serve this skill to the file reader only. Bash
then reports `No such file or directory` for `scripts/install.sh`. Do not
`cat`, `cp`, or `bash` that virtual path. Use the `curl` command above. If
`curl` cannot reach GitHub and
`~/.local/share/brain-access/brain-automount.sh` is already executable, run
that installed script and do not search the disk for another copy. Do not
write credentials, tokens, or 1Password JSON into a temp directory.

From a git checkout, install the sibling script with `--local`. That copy is
version `dev`. The installer says so. Do not use `--local` on shared machines.

```bash
bash scripts/install.sh --local
```

Set `BRAIN_ALLOW_OTHER=1` only if other local users must see the mount (also
requires `user_allow_other` in `/etc/fuse.conf`). Do not pass `-o allow_other`
otherwise.

## Version

`brain-automount.sh --version` prints only the version and exits 0. It does
not mount, take the lock, call `op`, or use the network.

To see whether an install is behind the latest release, do not call the GitHub
API (60 unauthenticated requests per hour, shared by every agent on the
machine). Follow the redirect and take the tag from the final URL:

```bash
installed="$(~/.local/share/brain-access/brain-automount.sh --version)"
final="$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/diegomarino/grok-greppable-brain/releases/latest)"
latest="${final##*/}"
printf '%s\n%s\n' "$installed" "$latest" | sort -V
```

If the two versions differ, run the install command again. When versions must
be ordered, use `sort -V`, never a plain string comparison.

The automount script checks this only when it is about to mount, not on later
use of a healthy mount. The check never prevents a mount. If GitHub does not
respond, it mounts the installed version and prints a warning.

## Stuck lock

An older automount could leave `tigrisfs` or `op daemon` holding
`${BRAIN_CACHE_DIR:-$HOME/.cache/brain-automount}/lock` after the script
exited. Later mounts then wait 120s and exit 6. The message lists the PIDs
and process names when `fuser` or `lsof` is available. The script does not
stop those processes.

After upgrading a machine that still has that lock:

```bash
lock="${BRAIN_CACHE_DIR:-$HOME/.cache/brain-automount}/lock"
fuser -v "$lock" || true
lsof "$lock" || true
```

Stopping an `op daemon` that holds the lock is safe. Stopping a `tigrisfs`
that holds the lock is not safe when that process is serving the live mount
at `${BRAIN_MOUNTPOINT:-/workspace/brain}`: it takes the brain down for every
agent on the machine.

Tell the two apart before stopping anything. The mountpoint is a healthy
FUSE mount when the awk line below is present and `timeout 5 ls` on that
path succeeds. That `tigrisfs` PID is the one serving it when
`/proc/PID/cmdline` includes the same mountpoint.

```bash
mp="${BRAIN_MOUNTPOINT:-/workspace/brain}"
awk -v mp="$mp" '$2==mp && $3 ~ /^fuse/' /proc/mounts
tr '\0' ' ' < /proc/PID/cmdline; echo
```

If both match, leave that `tigrisfs` running and stop only an `op daemon`
that still holds the lock. Stop a `tigrisfs` only when it is stale: the awk
line is empty, or `ls` fails (including "Transport endpoint is not
connected"). Confirm the command name, then `kill PID`. When `fuser` and
`lsof` report nobody on the lock, the lock is free. Mount again.

## Credentials

Never hardcode account, vault, item, or bucket values. Never print secrets.
Pick **one** of two modes.

If `OP_SERVICE_ACCOUNT_TOKEN` is set, 1Password mode is used and ambient
`AWS_*` / `BRAIN_BUCKET` env vars are ignored. Direct AWS env vars apply only
when the token is unset.

Leading and trailing spaces, carriage returns, and newlines are removed from
`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_ENDPOINT_URL_S3`,
`AWS_REGION`, and `BRAIN_BUCKET`, whether they come from 1Password or the
environment. If a required value is empty after that, the script exits 2.

### Option A: 1Password (recommended)

Set on the bot/machine: `OP_SERVICE_ACCOUNT_TOKEN`, `BRAIN_OP_VAULT`, and
`BRAIN_OP_ITEM` (no defaults).

Put these fields in that 1Password item: `AWS_ACCESS_KEY_ID`,
`AWS_SECRET_ACCESS_KEY`, `BRAIN_BUCKET`. Optional: `AWS_ENDPOINT_URL_S3`
(default `https://t3.storage.dev`), `AWS_REGION` (default `auto`).

### Option B: Direct environment variables (no 1Password)

Leave `OP_SERVICE_ACCOUNT_TOKEN` unset. Set `AWS_ACCESS_KEY_ID`,
`AWS_SECRET_ACCESS_KEY`, and `BRAIN_BUCKET`. Optional:
`AWS_ENDPOINT_URL_S3` (default `https://t3.storage.dev`), `AWS_REGION`
(default `auto`).

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Mount is healthy and read-write |
| 2 | Credentials or 1Password missing/invalid |
| 3 | tigrisfs install failed |
| 4 | Mount/FUSE failed |
| 5 | Mounted but read-write check failed |
| 6 | Lock not acquired within 120s (message lists holding PIDs and names), mountpoint problem, or orphan reconcile copy failed (orphan is kept) |

## Local leftover directory

If `${BRAIN_MOUNTPOINT:-/workspace/brain}` exists, is **not** a FUSE mount, and
is not empty, automount does not refuse and does not delete it. It `mv`s the
directory to a sibling `<mountpoint>.orphan-<YYYYMMDD-HHMMSS>`, recreates an
empty mountpoint, mounts the bucket, then copies from the orphan **only files
that do not already exist** in the bucket. Files that exist in both but differ
in size are left untouched (the bucket is the source of truth) and listed on
stderr and in the tigrisfs log. The orphan is kept for a human to delete.

Never `rm -rf` the orphan. Review the log lines `uploaded:` and `differed:`
first. A copy failure exits 6 and keeps the orphan.

A path listed in `/proc/mounts` is never moved aside, even if it is not FUSE.

## Verify

After a non-zero wait, list `/workspace/brain` and **read a file** from it
before declaring the mount fixed.

## Safety

- Never print secrets, tokens, or 1Password JSON.
- Never `rm -rf /workspace/brain` without checking `/proc/mounts` first. If it
  is a FUSE mount, unmount it (`fusermount3 -uz` / `fusermount -uz`) instead of
  deleting through the mount.
- A FUSE mount needs a Linux shell with `/dev/fuse`. On a shell-less surface
  (for example Slack) say so: this skill cannot mount there. Pair read-only
  access with an MCP server if one is configured.
- Stopping an `op daemon` that holds the mount lock is safe. Do not stop a
  `tigrisfs` that is serving the live mount. See **Stuck lock**.
