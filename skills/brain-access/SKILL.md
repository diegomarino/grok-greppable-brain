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

From the directory containing this `SKILL.md`, run:

```bash
bash scripts/install.sh
BRAIN_QUIET=0 ~/.local/share/brain-access/brain-automount.sh
```

`install.sh` copies `brain-automount.sh` to `~/.local/share/brain-access/` and
inserts an idempotent `# >>> brain-access >>>` block at the **top** of
`~/.bashrc`. That hook runs only in interactive shells (`bash -ic`), not in
non-interactive `bash -c`. If this turn used a non-interactive shell, run
`~/.local/share/brain-access/brain-automount.sh` explicitly.

The hook treats the mount as healthy only when `/proc/mounts` lists a FUSE
entry for `${BRAIN_MOUNTPOINT:-/workspace/brain}` **and**
`timeout 5 ls` on that path succeeds, so a dead
"Transport endpoint is not connected" mount is remounted.

Set `BRAIN_ALLOW_OTHER=1` only if other local users must see the mount (also
requires `user_allow_other` in `/etc/fuse.conf`). Do not pass `-o allow_other`
otherwise.

## Credentials

Never hardcode account, vault, item, or bucket values. Never print secrets.

If `OP_SERVICE_ACCOUNT_TOKEN` is set, 1Password mode is used and ambient
`AWS_*` / `BUCKET_NAME` env vars are cleared (no fallback). `BRAIN_BUCKET`
remains an explicit bucket override. Direct AWS env vars apply only when the
token is unset.

### 1Password (recommended)

Requires `OP_SERVICE_ACCOUNT_TOKEN`, `BRAIN_OP_VAULT`, and `BRAIN_OP_ITEM`
(no defaults). Optional override:

| Variable | Default |
| --- | --- |
| `BRAIN_BUCKET` | item field `BUCKET_NAME` |

The item must provide fields `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`.
Optional fields: `AWS_ENDPOINT_URL_S3` (default `https://t3.storage.dev`),
`AWS_REGION` (default `auto`), `BUCKET_NAME` (used when `BRAIN_BUCKET` is unset).

### Direct environment variables (no 1Password)

Requires `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and `BRAIN_BUCKET`.
Optional: `AWS_ENDPOINT_URL_S3` (default `https://t3.storage.dev`),
`AWS_REGION` (default `auto`).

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
