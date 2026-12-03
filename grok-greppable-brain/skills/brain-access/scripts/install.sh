#!/usr/bin/env bash
# Install brain-automount.sh and an idempotent ~/.bashrc hook at the top of the file.
set -euo pipefail

: "${HOME:?HOME must be set}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$SCRIPT_DIR/brain-automount.sh"
DST_DIR="$HOME/.local/share/brain-access"
DST="$DST_DIR/brain-automount.sh"
BASHRC="$HOME/.bashrc"
MARKER_BEGIN="# >>> brain-access >>>"
MARKER_END="# <<< brain-access <<<"

if [[ ! -f "$SRC" ]]; then
  printf 'brain-access install: missing %s\n' "$SRC" >&2
  exit 1
fi

mkdir -p "$DST_DIR"
if [[ ! "$SRC" -ef "$DST" ]]; then
  install -m755 "$SRC" "$DST"
fi

bashrc_block() {
  cat <<'EOF'
# >>> brain-access >>>
# Remount ${BRAIN_MOUNTPOINT:-/workspace/brain} (TigrisFS) before any
# non-interactive return guard. This block runs only in interactive shells
# (bash -ic / login). Agents using non-interactive bash -c should run
# ~/.local/share/brain-access/brain-automount.sh explicitly if needed.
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
cleanup() {
  rm -f "$tmp_body" "${tmp_body}.norm" "$tmp_out"
}
trap cleanup EXIT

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

printf 'brain-access install: wrote %s and updated %s\n' "$DST" "$BASHRC"
