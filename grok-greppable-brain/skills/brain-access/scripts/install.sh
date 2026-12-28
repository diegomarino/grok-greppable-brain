#!/usr/bin/env bash
# Install brain-automount.sh and an idempotent ~/.bashrc hook at the top of the file.
# Default: download the latest release. --local installs the sibling development script.
set -euo pipefail

: "${HOME:?HOME must be set}"

DST_DIR="$HOME/.local/share/brain-access"
DST="$DST_DIR/brain-automount.sh"
BASHRC="$HOME/.bashrc"
MARKER_BEGIN="# >>> brain-access >>>"
MARKER_END="# <<< brain-access <<<"
RELEASE_URL="https://github.com/diegomarino/grok-greppable-brain/releases/latest/download/brain-automount.sh"

use_local=0
if [[ $# -gt 1 ]]; then
  printf 'brain-access install: unexpected arguments\n' >&2
  exit 1
fi
if [[ $# -eq 1 ]]; then
  if [[ "$1" != "--local" ]]; then
    printf 'brain-access install: unknown argument %s\n' "$1" >&2
    exit 1
  fi
  use_local=1
fi

tmp=""
tmp_body=""
tmp_out=""
cleanup() {
  if [[ -n "$tmp" && -e "$tmp" ]]; then
    rm -f -- "$tmp"
  fi
  if [[ -n "$tmp_body" ]]; then
    rm -f -- "$tmp_body" "${tmp_body}.norm"
  fi
  if [[ -n "$tmp_out" ]]; then
    rm -f -- "$tmp_out"
  fi
}
trap cleanup EXIT

mkdir -p "$DST_DIR"
# Same directory as the destination so mv replaces the directory entry only.
tmp="$(mktemp "${DST_DIR}/.brain-automount.XXXXXX")"

if [[ "$use_local" -eq 1 ]]; then
  script_path="${BASH_SOURCE[0]:-}"
  if [[ -z "$script_path" || ! -f "$script_path" ]]; then
    printf 'brain-access install: --local requires running install.sh from a file\n' >&2
    exit 1
  fi
  script_dir="$(cd "$(dirname "$script_path")" && pwd)"
  src="$script_dir/brain-automount.sh"
  if [[ ! -f "$src" ]]; then
    printf 'brain-access install: missing %s\n' "$src" >&2
    exit 1
  fi
  cp -- "$src" "$tmp"
else
  if ! command -v curl >/dev/null 2>&1; then
    printf 'brain-access install: curl is required; existing install left unchanged\n' >&2
    exit 1
  fi
  if ! curl -fsSL --retry 3 --retry-delay 1 -o "$tmp" "$RELEASE_URL"; then
    printf 'brain-access install: failed to download %s; existing install left unchanged\n' "$RELEASE_URL" >&2
    exit 1
  fi
fi

if ! bash -n "$tmp"; then
  printf 'brain-access install: bash -n failed; existing install left unchanged\n' >&2
  exit 1
fi

if ! ver="$(bash "$tmp" --version 2>/dev/null)"; then
  printf 'brain-access install: brain-automount.sh --version failed; existing install left unchanged\n' >&2
  exit 1
fi
if [[ -z "$ver" || "$ver" == *$'\n'* || "$ver" == *$'\r'* ]]; then
  printf 'brain-access install: brain-automount.sh --version did not print a single version; existing install left unchanged\n' >&2
  exit 1
fi
if [[ "$use_local" -eq 0 && "$ver" == "dev" ]]; then
  printf 'brain-access install: refusing to install version dev; existing install left unchanged\n' >&2
  exit 1
fi
if [[ "$use_local" -eq 1 && "$ver" == "dev" ]]; then
  printf 'brain-access install: warning: installing local development copy (version dev)\n' >&2
fi

chmod 755 "$tmp"
mv -f -- "$tmp" "$DST"
tmp=""

bashrc_block() {
  cat <<'EOF'
# >>> brain-access >>>
# Remount ${BRAIN_MOUNTPOINT:-/workspace/brain} (TigrisFS) before any
# non-interactive return guard. This block runs in interactive shells
# (bash -ic / login), including the exec-daemon startup shell, which
# typically has no scoped secrets. OP_SERVICE_ACCOUNT_TOKEN and AWS_* are
# injected on later non-interactive bash -c commands, which do not read
# ~/.bashrc. Agents must run
# ~/.local/share/brain-access/brain-automount.sh explicitly when
# /workspace/brain is not mounted.
# /proc/mounts alone is not enough: a dead FUSE entry still lists while ls fails.
_ba_mp="${BRAIN_MOUNTPOINT:-/workspace/brain}"
_ba_ok=0
if [ -r /proc/mounts ] && awk -v mp="$_ba_mp" '$2==mp && $3 ~ /^fuse/' /proc/mounts | grep -q . \
  && timeout 5 ls "$_ba_mp" >/dev/null 2>&1; then
  _ba_ok=1
fi
if [ "$_ba_ok" -eq 0 ]; then
  _ba_s="$HOME/.local/share/brain-access/brain-automount.sh"
  if [ -x "$_ba_s" ]; then
    if [ -t 0 ]; then
      BRAIN_QUIET=1 "$_ba_s" >/dev/null 2>&1 &
    else
      BRAIN_QUIET=1 timeout 60 "$_ba_s" >/dev/null 2>&1 || true
    fi
  fi
  unset _ba_s
fi
unset _ba_ok _ba_mp
# <<< brain-access <<<
EOF
}

strip_block() {
  awk -v begin="$MARKER_BEGIN" -v end="$MARKER_END" '
    $0 == begin { skip=1; next }
    $0 == end { skip=0; next }
    skip { next }
    { print }
  '
}

tmp_body="$(mktemp)"
tmp_out="$(mktemp)"

if [[ -e "$BASHRC" && ! -f "$BASHRC" ]]; then
  printf 'brain-access install: %s exists and is not a regular file\n' "$BASHRC" >&2
  exit 1
fi

if [[ -f "$BASHRC" ]]; then
  strip_block < "$BASHRC" > "$tmp_body"
else
  : > "$tmp_body"
fi

# Drop leftover leading blank lines so re-runs do not stack separators.
awk 'BEGIN { skip=1 } skip && /^[[:space:]]*$/ { next } { skip=0; print }' \
  "$tmp_body" > "${tmp_body}.norm"
mv -f "${tmp_body}.norm" "$tmp_body"

{
  bashrc_block
  if [[ -s "$tmp_body" ]]; then
    printf '\n'
    cat "$tmp_body"
  fi
} > "$tmp_out"

# Write in place so a symlink ~/.bashrc is preserved (mv would replace it).
# Truncating an existing file keeps its mode; a new file follows umask.
cat "$tmp_out" > "$BASHRC"
trap - EXIT
rm -f "$tmp_body" "$tmp_out"
tmp_body=""
tmp_out=""

printf 'brain-access install: installed %s version %s and updated %s\n' "$DST" "$ver" "$BASHRC"
