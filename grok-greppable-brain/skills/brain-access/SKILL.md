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

If the awk line is empty, or `ls` fails (including "Transport endpoint is not
connected"), the mount is missing or dead. Mount it before any read or write.

## Install and mount

`install.sh` is idempotent. Run it whenever the current `scripts/install.sh`
and `scripts/brain-automount.sh` are readable, even if
`~/.local/share/brain-access/brain-automount.sh` already exists. That refreshes
the installed automounter and repairs the `~/.bashrc` hook after a plugin
update. Skip install only when those scripts are not readable. Use the first
step that applies. Do not search the disk for another copy.

1. **Scripts on disk.** In the directory that contains this `SKILL.md`, if
   `test -f scripts/install.sh` and `test -f scripts/brain-automount.sh` both
   succeed:

```bash
bash scripts/install.sh
BRAIN_QUIET=0 ~/.local/share/brain-access/brain-automount.sh
```

2. **Virtualized plugin files.** Some hosts (including Grok Bot) serve this
   skill to the file reader only. Bash then reports `No such file or
   directory` for `scripts/install.sh`. Do not `cat`, `cp`, or `bash` that
   virtual path. Read `scripts/install.sh` and `scripts/brain-automount.sh`
   from this skill directory with the file reader and write those exact bytes
   (shebang included; do not edit or reformat) into a new temp directory, with
   `brain-automount.sh` beside `install.sh`. `install.sh` finds its sibling
   via `BASH_SOURCE`. Write nothing else there: no credentials, tokens, or
   1Password JSON. Do this even when an automounter is already installed, so
   the installed copy matches the loaded skill.

```bash
tmpdir="$(mktemp -d)"
printf '%s\n' "$tmpdir"
```

   After both files are in `$tmpdir`, run this in the same shell (if `$tmpdir`
   is unset, use the printed path):

```bash
if bash "$tmpdir/install.sh"; then
  rm -rf "$tmpdir"
  BRAIN_QUIET=0 ~/.local/share/brain-access/brain-automount.sh
else
  status=$?
  printf 'brain-access: install.sh failed (%s); left %s\n' "$status" "$tmpdir" >&2
fi
```

   On failure, stop. `$tmpdir` holds only those two scripts.

3. **Already installed, scripts not readable.** If
   `~/.local/share/brain-access/brain-automount.sh` is executable and neither
   disk nor the file reader can see the current scripts, run it and do not
   reinstall:

```bash
BRAIN_QUIET=0 ~/.local/share/brain-access/brain-automount.sh
```

4. **Public download.** Only if that automounter is missing and the file
   reader cannot see the scripts, download the public copies from this
   repository's default branch. No tokens, no private URLs, no credentials on
   the command line. Prefer step 2 whenever the file reader has the scripts,
   so the installed copies match the loaded skill.

```bash
tmpdir="$(mktemp -d)"
base="https://raw.githubusercontent.com/diegomarino/grok-greppable-brain/main/grok-greppable-brain/skills/brain-access/scripts"
curl -fsSL --retry 3 --retry-delay 1 -o "$tmpdir/install.sh" "$base/install.sh"
curl -fsSL --retry 3 --retry-delay 1 -o "$tmpdir/brain-automount.sh" "$base/brain-automount.sh"
if bash "$tmpdir/install.sh"; then
  rm -rf "$tmpdir"
  BRAIN_QUIET=0 ~/.local/share/brain-access/brain-automount.sh
else
  status=$?
  printf 'brain-access: install.sh failed (%s); left %s\n' "$status" "$tmpdir" >&2
fi
```

`install.sh` copies `brain-automount.sh` to `~/.local/share/brain-access/` and
inserts an idempotent `# >>> brain-access >>>` block at the **top** of
`~/.bashrc`. That hook runs only in interactive shells (`bash -ic`), not in
non-interactive `bash -c`. If this turn used a non-interactive shell, the
explicit `brain-automount.sh` command above is required.

The hook treats the mount as healthy only when `/proc/mounts` lists a FUSE
entry for `${BRAIN_MOUNTPOINT:-/workspace/brain}` **and**
`timeout 5 ls` on that path succeeds, so a dead
"Transport endpoint is not connected" mount is remounted.

Set `BRAIN_ALLOW_OTHER=1` only if other local users must see the mount (also
requires `user_allow_other` in `/etc/fuse.conf`). Do not pass `-o allow_other`
otherwise.

## Credentials

Never hardcode account, vault, item, or bucket values. Never print secrets.
Pick **one** of two modes.

If `OP_SERVICE_ACCOUNT_TOKEN` is set, 1Password mode is used and ambient
`AWS_*` / `BRAIN_BUCKET` env vars are ignored. Direct AWS env vars apply only
when the token is unset.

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
| 6 | Other (lock or mountpoint) |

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
