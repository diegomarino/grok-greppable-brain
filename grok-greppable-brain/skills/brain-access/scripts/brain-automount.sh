#!/usr/bin/env bash
# Mount a Tigris S3 bucket at /workspace/brain using tigrisfs.
# Credentials travel only via environment variables (never argv, never disk).
# A non-empty unmounted mountpoint is moved to a sibling *.orphan-* directory
# (never deleted) and missing files are copied into the bucket after mount.
set -u
set -o pipefail

# Stamped by the release workflow. Stays "dev" in git; do not edit by hand.
BRAIN_AUTOMOUNT_VERSION="dev"

if [[ "${1:-}" == "--version" ]]; then
  printf '%s\n' "$BRAIN_AUTOMOUNT_VERSION"
  exit 0
fi

umask 077

readonly EXIT_OK=0
readonly EXIT_CREDS=2
readonly EXIT_TFS=3
readonly EXIT_FUSE=4
readonly EXIT_RW=5
readonly EXIT_OTHER=6

readonly TFS_VERSION="1.2.4"
readonly TFS_SHA256_AMD64="94e5e73df98186c87aec9e8bb1338fdbc92915f00f98cd3508f8f2f40764159a"
readonly TFS_SHA256_ARM64="14c07933aa7fa6916c9ee2eff7dcbce03208c90b524df868e8a16ecfd6ad61b8"

readonly OP_VERSION="2.42.0"
readonly OP_SHA256_AMD64="261fe3844a43e7e83a3d85e8a9f36411729436a1d3add1dc7dd46cbbceebe9e5"
readonly OP_SHA256_ARM64="e56c379fabafb393ce699258e484694abe464870fb41f35ce1b5c3f17868ba61"

: "${HOME:?HOME must be set}"
: "${BRAIN_MOUNTPOINT:=/workspace/brain}"
: "${BRAIN_BUCKET:=}"
: "${BRAIN_OP_VAULT:=}"
: "${BRAIN_OP_ITEM:=}"
: "${BRAIN_QUIET:=0}"
: "${BRAIN_ALLOW_OTHER:=0}"
: "${BRAIN_TOOLS_DIR:=/workspace/.tools}"
: "${XDG_CACHE_HOME:=$HOME/.cache}"
: "${BRAIN_CACHE_DIR:=$XDG_CACHE_HOME/brain-automount}"

MP="$BRAIN_MOUNTPOINT"
TOOLS="$BRAIN_TOOLS_DIR"
STATE="$BRAIN_CACHE_DIR"
OP_VAULT="$BRAIN_OP_VAULT"
OP_ITEM="$BRAIN_OP_ITEM"
TFS_BIN="$TOOLS/bin/tigrisfs"
OP_BIN="$HOME/.local/bin/op"
FUSERMOUNT=""
ORPHAN_DIR=""

# Tests may point this at a fake /proc/mounts. Unset in production.
: "${BRAIN_TEST_PROC_MOUNTS:=}"

log() {
  if [[ "${BRAIN_QUIET}" != "1" ]]; then
    printf 'brain-automount: %s\n' "$*" >&2
  fi
}

err() {
  printf 'brain-automount: %s\n' "$*" >&2
}

# Always print to stderr and append to the tigrisfs log (not silenced by BRAIN_QUIET).
# The ~/.bashrc hook redirects stdout/stderr, so the log is the durable record.
note() {
  err "$*"
  if [[ -n "${STATE:-}" ]]; then
    mkdir -p "$STATE" 2>/dev/null || true
    printf 'brain-automount: %s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf '?')" "$*" >> "$STATE/tigrisfs.log" 2>/dev/null || true
  fi
}

die() {
  local code="$1"
  shift
  note "$*"
  exit "$code"
}

mounts_table() {
  if [[ -n "${BRAIN_TEST_PROC_MOUNTS:-}" ]]; then
    printf '%s' "$BRAIN_TEST_PROC_MOUNTS"
  else
    printf '%s' /proc/mounts
  fi
}

# Drop leading and trailing space, CR, and LF. Does not print the value.
trim_edges() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v"
}

sanitize_credential_fields() {
  local key val
  for key in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ENDPOINT_URL_S3 AWS_REGION BRAIN_BUCKET; do
    if [[ -n "${!key+x}" ]]; then
      val="${!key}"
      val="$(trim_edges "$val")"
      printf -v "$key" '%s' "$val"
    fi
  done
  if [[ -z "${AWS_ENDPOINT_URL_S3:-}" ]]; then
    AWS_ENDPOINT_URL_S3="https://t3.storage.dev"
  fi
  if [[ -z "${AWS_REGION:-}" ]]; then
    AWS_REGION="auto"
  fi
}

# PIDs and command names that have the lock file open, excluding this process.
lock_holders() {
  local line pid cmd holders="" self pids rest pid_clean seen=""
  self="$$"
  if command -v lsof >/dev/null 2>&1; then
    pid=""
    while IFS= read -r line || [[ -n "$line" ]]; do
      case "$line" in
        p*) pid="${line#p}" ;;
        c*)
          cmd="${line#c}"
          cmd="${cmd//[^[:alnum:]_.+-]/}"
          if [[ -n "$pid" && "$pid" != "$self" ]]; then
            case " $seen " in
              *" $pid "*) ;;
              *)
                seen="$seen $pid"
                if [[ -n "$cmd" ]]; then
                  holders="${holders:+$holders, }${pid} (${cmd})"
                else
                  holders="${holders:+$holders, }${pid}"
                fi
                ;;
            esac
          fi
          ;;
      esac
    done < <(lsof -F pc "$STATE/lock" 2>/dev/null || true)
  fi
  if [[ -z "$holders" ]] && command -v fuser >/dev/null 2>&1; then
    pids="$(fuser "$STATE/lock" 2>&1 || true)"
    rest="${pids#*:}"
    for pid in $rest; do
      pid_clean="${pid//[^0-9]/}"
      [[ -n "$pid_clean" && "$pid_clean" != "$self" ]] || continue
      case " $seen " in
        *" $pid_clean "*) continue ;;
      esac
      seen="$seen $pid_clean"
      cmd="$(ps -p "$pid_clean" -o comm= 2>/dev/null || true)"
      cmd="${cmd//[^[:alnum:]_.+-]/}"
      if [[ -n "$cmd" ]]; then
        holders="${holders:+$holders, }${pid_clean} (${cmd})"
      else
        holders="${holders:+$holders, }${pid_clean}"
      fi
    done
  fi
  if [[ -z "$holders" ]]; then
    printf '%s' "unknown"
  else
    printf '%s' "$holders"
  fi
}

# Compare with the latest release tag. Never changes the mount outcome.
check_release_version() {
  local url final tag first
  url="https://github.com/diegomarino/grok-greppable-brain/releases/latest"
  VERSION_NOTICE=""
  if ! command -v curl >/dev/null 2>&1; then
    VERSION_NOTICE="could not reach GitHub releases; mounting installed version ${BRAIN_AUTOMOUNT_VERSION}"
    err "$VERSION_NOTICE"
    return 0
  fi
  if ! final="$(curl -fsSL --connect-timeout 5 --max-time 10 -o /dev/null -w '%{url_effective}' "$url" 2>/dev/null)"; then
    VERSION_NOTICE="could not reach GitHub releases; mounting installed version ${BRAIN_AUTOMOUNT_VERSION}"
    err "$VERSION_NOTICE"
    return 0
  fi
  tag="${final##*/}"
  if [[ ! "$tag" =~ ^[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,2}\.[0-9]+$ ]]; then
    VERSION_NOTICE="could not read the latest release tag; mounting installed version ${BRAIN_AUTOMOUNT_VERSION}"
    err "$VERSION_NOTICE"
    return 0
  fi
  if [[ "$tag" == "$BRAIN_AUTOMOUNT_VERSION" ]]; then
    return 0
  fi
  first="$(printf '%s\n%s\n' "$BRAIN_AUTOMOUNT_VERSION" "$tag" | sort -V | sed -n '1p')"
  if [[ "$first" == "$BRAIN_AUTOMOUNT_VERSION" ]]; then
    VERSION_NOTICE="installed automount ${BRAIN_AUTOMOUNT_VERSION} is behind release ${tag}; re-run install.sh (mounting anyway)"
  else
    VERSION_NOTICE="installed automount ${BRAIN_AUTOMOUNT_VERSION} does not match release ${tag}; re-run install.sh (mounting anyway)"
  fi
  err "$VERSION_NOTICE"
  return 0
}

record_version() {
  mkdir -p "$STATE"
  printf 'brain-automount version %s\n' "$BRAIN_AUTOMOUNT_VERSION" >> "$STATE/tigrisfs.log"
  if [[ -n "${VERSION_NOTICE:-}" ]]; then
    printf 'brain-automount: %s\n' "$VERSION_NOTICE" >> "$STATE/tigrisfs.log"
  fi
  log "version ${BRAIN_AUTOMOUNT_VERSION}"
}

is_mounted() {
  awk -v mp="$MP" '$2==mp && $3 ~ /^fuse/' "$(mounts_table)" | grep -q .
}

# Any /proc/mounts row for this path, including a live non-FUSE mount.
is_path_mounted() {
  awk -v mp="$MP" '$2==mp' "$(mounts_table)" | grep -q .
}

rw_check() {
  local f
  f="$MP/.brain-automount-rw-$$-$RANDOM"
  # Intentional single quotes: expand $1 inside the timed shell, not here.
  # shellcheck disable=SC2016
  timeout 30 bash -c '
    set -euo pipefail
    f="$1"
    printf "ok\n" > "$f"
    test "$(cat "$f")" = "ok"
    rm -f "$f"
  ' bash "$f"
}

fast_path() {
  is_mounted || return 1
  timeout 10 ls "$MP" >/dev/null 2>&1 || return 1
  rw_check || return 1
  return 0
}

arch_name() {
  case "$(uname -m)" in
    x86_64) printf '%s\n' amd64 ;;
    aarch64|arm64) printf '%s\n' arm64 ;;
    *) die "$EXIT_OTHER" "unsupported architecture: $(uname -m) (need x86_64 or aarch64)" ;;
  esac
}

sha256_of() {
  sha256sum "$1" | awk '{print $1}'
}

verify_sha256() {
  local file="$1" expected="$2" actual
  actual="$(sha256_of "$file")"
  if [[ "$actual" != "$expected" ]]; then
    err "SHA256 mismatch for $(basename "$file")"
    err "  expected $expected"
    err "  actual   $actual"
    return 1
  fi
}

extract_zip() {
  local zip="$1" dest="$2"
  mkdir -p "$dest"
  if command -v unzip >/dev/null 2>&1; then
    unzip -qo "$zip" -d "$dest"
  elif command -v python3 >/dev/null 2>&1; then
    python3 - "$zip" "$dest" <<'PY'
import sys, zipfile
zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])
PY
  else
    return 1
  fi
}

op_version_string() {
  local bin="$1"
  # Close the mount lock fd. `op` may leave `op daemon` running in the background.
  "$bin" --version 9>&- 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1
}

op_bin_ok() {
  local pin_ver pin_hash actual
  [[ -x "$OP_BIN" && -f "$OP_BIN.pin" ]] || return 1
  read -r pin_ver pin_hash < "$OP_BIN.pin" || return 1
  actual="$(sha256_of "$OP_BIN")"
  [[ "$pin_ver" == "$OP_VERSION" && -n "$pin_hash" && "$actual" == "$pin_hash" ]]
}

op_path_ok() {
  local found ver
  found="$(command -v op 2>/dev/null || true)"
  [[ -n "$found" && -x "$found" ]] || return 1
  ver="$(op_version_string "$found")"
  [[ "$ver" == "$OP_VERSION" ]]
}

ensure_op() {
  local arch url sha tmpdir zip bin
  export PATH="$HOME/.local/bin:${PATH}"
  if op_bin_ok; then
    return 0
  fi
  if op_path_ok; then
    return 0
  fi
  arch="$(arch_name)"
  case "$arch" in
    amd64) sha="$OP_SHA256_AMD64" ;;
    arm64) sha="$OP_SHA256_ARM64" ;;
  esac
  url="https://cache.agilebits.com/dist/1P/op2/pkg/v${OP_VERSION}/op_linux_${arch}_v${OP_VERSION}.zip"
  tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/brain-op.XXXXXX")"
  zip="$tmpdir/op.zip"
  log "installing 1Password CLI v${OP_VERSION} (${arch})"
  if ! curl -fsSL --retry 3 --retry-delay 1 -o "$zip" "$url"; then
    rm -rf "$tmpdir"
    die "$EXIT_CREDS" "failed to download 1Password CLI from $url"
  fi
  if ! verify_sha256 "$zip" "$sha"; then
    rm -rf "$tmpdir"
    die "$EXIT_CREDS" "refusing to install 1Password CLI (checksum failed)"
  fi
  if ! extract_zip "$zip" "$tmpdir/out"; then
    rm -rf "$tmpdir"
    die "$EXIT_CREDS" "failed to unpack 1Password CLI zip (need unzip or python3)"
  fi
  bin="$(find "$tmpdir/out" -type f -name op -print -quit)"
  if [[ -z "$bin" ]]; then
    rm -rf "$tmpdir"
    die "$EXIT_CREDS" "1Password CLI zip did not contain an op binary"
  fi
  mkdir -p "$HOME/.local/bin"
  if ! install -m755 "$bin" "$OP_BIN"; then
    rm -rf "$tmpdir"
    die "$EXIT_CREDS" "failed to install 1Password CLI to $OP_BIN"
  fi
  printf '%s %s\n' "$OP_VERSION" "$(sha256_of "$OP_BIN")" > "$OP_BIN.pin" || {
    rm -rf "$tmpdir"
    die "$EXIT_CREDS" "failed to record 1Password CLI pin"
  }
  rm -rf "$tmpdir"
  op_bin_ok || die "$EXIT_CREDS" "op at $OP_BIN failed version/digest check after install"
}

load_fields_from_op_json() {
  python3 -c '
import json, shlex, sys

data = json.load(sys.stdin)
fields = {}
for f in data.get("fields") or []:
    key = f.get("label") or f.get("id") or ""
    if not key:
        continue
    val = f.get("value")
    if val is None:
        continue
    fields[key] = str(val)

wanted = (
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_ENDPOINT_URL_S3",
    "AWS_REGION",
    "BRAIN_BUCKET",
)
for key in wanted:
    if key in fields and fields[key] != "":
        print("export {}={}".format(key, shlex.quote(fields[key])))
'
}

load_credentials() {
  local item_json eval_out op_conf
  # Never leak credentials through bash -x.
  set +x

  if [[ -n "${OP_SERVICE_ACCOUNT_TOKEN:-}" ]]; then
    if [[ -z "$OP_VAULT" || -z "$OP_ITEM" ]]; then
      die "$EXIT_CREDS" "OP_SERVICE_ACCOUNT_TOKEN is set; also set BRAIN_OP_VAULT and BRAIN_OP_ITEM. 1Password mode does not fall back to AWS_* environment variables."
    fi
    # Do not mix ambient AWS_* / BRAIN_BUCKET with 1Password fields.
    unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ENDPOINT_URL_S3 AWS_REGION BRAIN_BUCKET
    ensure_op
    op_conf="${OP_CONFIG_DIR:-$HOME/.config/op}"
    if [[ -d "$op_conf" ]]; then
      chmod 700 "$op_conf" || true
    fi
    if ! timeout 30 op whoami >/dev/null 2>&1 9>&-; then
      die "$EXIT_CREDS" "1Password CLI failed (op whoami). Check OP_SERVICE_ACCOUNT_TOKEN."
    fi
    if ! command -v python3 >/dev/null 2>&1; then
      die "$EXIT_CREDS" "python3 is required to parse 1Password item JSON"
    fi
    if ! item_json="$(timeout 90 op item get "$OP_ITEM" --vault "$OP_VAULT" --format json 9>&-)"; then
      die "$EXIT_CREDS" "failed to read 1Password item '$OP_ITEM' in vault '$OP_VAULT'"
    fi
    if ! eval_out="$(printf '%s' "$item_json" | load_fields_from_op_json)"; then
      die "$EXIT_CREDS" "failed to parse 1Password item JSON"
    fi
    item_json=""
    eval "$eval_out"
    eval_out=""
    sanitize_credential_fields
    if [[ -z "${AWS_ACCESS_KEY_ID:-}" || -z "${AWS_SECRET_ACCESS_KEY:-}" || -z "${BRAIN_BUCKET:-}" ]]; then
      die "$EXIT_CREDS" "1Password item is missing AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, or BRAIN_BUCKET"
    fi
    return 0
  fi

  if [[ -n "${AWS_ACCESS_KEY_ID:-}" && -n "${AWS_SECRET_ACCESS_KEY:-}" && -n "${BRAIN_BUCKET:-}" ]]; then
    sanitize_credential_fields
    if [[ -z "$AWS_ACCESS_KEY_ID" || -z "$AWS_SECRET_ACCESS_KEY" || -z "$BRAIN_BUCKET" ]]; then
      die "$EXIT_CREDS" "AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, or BRAIN_BUCKET is empty"
    fi
    return 0
  fi

  die "$EXIT_CREDS" "no credentials. Set OP_SERVICE_ACCOUNT_TOKEN, BRAIN_OP_VAULT, and BRAIN_OP_ITEM (1Password item fields AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, BRAIN_BUCKET) or set AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, and BRAIN_BUCKET."
}

tfs_bin_ok() {
  local pin_ver pin_hash actual
  [[ -x "$TFS_BIN" && -f "$TFS_BIN.pin" ]] || return 1
  read -r pin_ver pin_hash < "$TFS_BIN.pin" || return 1
  actual="$(sha256_of "$TFS_BIN")"
  [[ "$pin_ver" == "$TFS_VERSION" && -n "$pin_hash" && "$actual" == "$pin_hash" ]]
}

ensure_tigrisfs() {
  local arch url sha tmpdir tarball bin
  if tfs_bin_ok; then
    return 0
  fi
  if [[ -e "$TFS_BIN" ]]; then
    log "replacing tigrisfs at $TFS_BIN (pinned v${TFS_VERSION})"
  fi
  arch="$(arch_name)"
  case "$arch" in
    amd64) sha="$TFS_SHA256_AMD64" ;;
    arm64) sha="$TFS_SHA256_ARM64" ;;
  esac
  url="https://github.com/tigrisdata/tigrisfs/releases/download/v${TFS_VERSION}/tigrisfs_${TFS_VERSION}_linux_${arch}.tar.gz"
  tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/brain-tfs.XXXXXX")"
  tarball="$tmpdir/tigrisfs.tar.gz"
  log "installing tigrisfs v${TFS_VERSION} (${arch}) to $TFS_BIN"
  if ! curl -fsSL --retry 3 --retry-delay 1 -o "$tarball" "$url"; then
    rm -rf "$tmpdir"
    die "$EXIT_TFS" "failed to download tigrisfs from $url"
  fi
  if ! verify_sha256 "$tarball" "$sha"; then
    rm -rf "$tmpdir"
    die "$EXIT_TFS" "refusing to install tigrisfs (checksum failed)"
  fi
  mkdir -p "$tmpdir/out"
  if ! tar -xzf "$tarball" -C "$tmpdir/out"; then
    rm -rf "$tmpdir"
    die "$EXIT_TFS" "failed to extract tigrisfs tarball"
  fi
  bin="$(find "$tmpdir/out" -type f -name tigrisfs -print -quit)"
  if [[ -z "$bin" ]]; then
    rm -rf "$tmpdir"
    die "$EXIT_TFS" "tigrisfs tarball did not contain a tigrisfs binary"
  fi
  mkdir -p "$(dirname "$TFS_BIN")"
  if ! install -m755 "$bin" "$TFS_BIN"; then
    rm -rf "$tmpdir"
    die "$EXIT_TFS" "failed to install tigrisfs to $TFS_BIN"
  fi
  printf '%s %s\n' "$TFS_VERSION" "$(sha256_of "$TFS_BIN")" > "$TFS_BIN.pin" || {
    rm -rf "$tmpdir"
    die "$EXIT_TFS" "failed to record tigrisfs pin"
  }
  rm -rf "$tmpdir"
  tfs_bin_ok || die "$EXIT_TFS" "tigrisfs at $TFS_BIN failed version/digest check after install"
}

check_fuse() {
  if [[ ! -e /dev/fuse ]]; then
    die "$EXIT_FUSE" "/dev/fuse is missing; FUSE is not available on this host"
  fi
  if [[ ! -r /dev/fuse || ! -w /dev/fuse ]]; then
    die "$EXIT_FUSE" "/dev/fuse is not read-write for this user"
  fi
  if command -v fusermount3 >/dev/null 2>&1; then
    FUSERMOUNT="fusermount3"
  elif command -v fusermount >/dev/null 2>&1; then
    FUSERMOUNT="fusermount"
  else
    die "$EXIT_FUSE" "fusermount3/fusermount not found"
  fi
}

cleanup_dead_mount() {
  local ls_ok=0 rw_ok=0
  if ! is_mounted; then
    return 0
  fi
  if timeout 5 ls "$MP" >/dev/null 2>&1; then
    ls_ok=1
  fi
  if [[ "$ls_ok" -eq 1 ]] && rw_check; then
    rw_ok=1
  fi
  if [[ "$ls_ok" -eq 1 && "$rw_ok" -eq 1 ]]; then
    return 0
  fi
  log "clearing stale or read-only mount at $MP"
  if [[ -n "$FUSERMOUNT" ]]; then
    "$FUSERMOUNT" -uz "$MP" >/dev/null 2>&1 || true
  fi
  sudo -n umount -l "$MP" >/dev/null 2>&1 || true
  if is_mounted; then
    die "$EXIT_OTHER" "could not unmount stale $MP"
  fi
}

# Record an orphan path so a later run can retry reconcile after a copy failure.
write_pending_orphan() {
  local path="$1"
  mkdir -p "$STATE" || die "$EXIT_OTHER" "failed to create $STATE"
  printf '%s\n' "$path" > "$STATE/pending-orphan" || die "$EXIT_OTHER" "failed to record pending orphan $path"
}

clear_pending_orphan() {
  rm -f -- "$STATE/pending-orphan"
}

load_pending_orphan() {
  local p
  if [[ -n "${ORPHAN_DIR:-}" ]]; then
    return 0
  fi
  if [[ ! -f "$STATE/pending-orphan" ]]; then
    return 0
  fi
  p="$(trim_edges "$(cat "$STATE/pending-orphan")")"
  if [[ -d "$p" && "$p" == "${MP}.orphan-"* ]]; then
    ORPHAN_DIR="$p"
    return 0
  fi
  note "ignoring stale pending-orphan file (not a directory named ${MP}.orphan-*)"
  clear_pending_orphan
}

# Existence: [ -e ]. Differed: size mismatch. Do not read file contents.
note_if_size_differs() {
  local src="$1" dest="$2" rel="$3"
  if [[ -f "$src" && -f "$dest" ]]; then
    if [[ "$(stat -c %s -- "$src")" != "$(stat -c %s -- "$dest")" ]]; then
      differed=$((differed + 1))
      differed_list+=("$rel")
    fi
  else
    differed=$((differed + 1))
    differed_list+=("$rel")
  fi
}

# Copy only files that are missing on the mount. Never overwrite. Never delete the orphan.
# Publish each new file with same-dir mktemp + mv so a failed copy cannot leave a
# partial destination that a later run would treat as an existing bucket object.
reconcile_orphan() {
  local orphan src rel dest dest_dir tmp uploaded=0 differed=0 copy_failed=0 enum_failed=0 failed_rel=""
  local -a uploaded_list=() differed_list=()
  local enum=""

  load_pending_orphan
  orphan="${ORPHAN_DIR:-}"
  if [[ -z "$orphan" ]]; then
    return 0
  fi
  if [[ ! -d "$orphan" ]]; then
    note "orphan path $orphan is missing; skipping reconcile"
    clear_pending_orphan
    ORPHAN_DIR=""
    return 0
  fi

  write_pending_orphan "$orphan"

  enum="$STATE/orphan-enum-$$"
  if ! find "$orphan" -type f -print0 > "$enum"; then
    enum_failed=1
  fi
  while IFS= read -r -d '' src; do
    rel="${src#"$orphan"/}"
    dest="$MP/$rel"
    if [[ ! -e "$dest" ]]; then
      dest_dir="$(dirname -- "$dest")"
      tmp=""
      if ! mkdir -p -- "$dest_dir"; then
        copy_failed=1
        failed_rel="$rel"
        break
      fi
      tmp="$(mktemp -- "$dest_dir/.brain-orphan-copy.XXXXXX")" || {
        copy_failed=1
        failed_rel="$rel"
        break
      }
      if ! cp --preserve=timestamps -- "$src" "$tmp"; then
        rm -f -- "$tmp"
        copy_failed=1
        failed_rel="$rel"
        break
      fi
      if [[ -e "$dest" ]]; then
        rm -f -- "$tmp"
        note_if_size_differs "$src" "$dest" "$rel"
      elif ! mv -- "$tmp" "$dest"; then
        rm -f -- "$tmp"
        copy_failed=1
        failed_rel="$rel"
        break
      else
        uploaded=$((uploaded + 1))
        uploaded_list+=("$rel")
      fi
    else
      note_if_size_differs "$src" "$dest" "$rel"
    fi
  done < "$enum"
  rm -f -- "$enum"

  note "reconcile from $orphan: uploaded ${uploaded} file(s) that were missing in the bucket"
  if [[ "$uploaded" -gt 0 ]]; then
    for rel in "${uploaded_list[@]}"; do
      note "  uploaded: $rel"
    done
  fi
  note "reconcile from $orphan: ${differed} file(s) differed and were left untouched (bucket is source of truth)"
  if [[ "$differed" -gt 0 ]]; then
    for rel in "${differed_list[@]}"; do
      note "  differed: $rel"
    done
  fi
  note "orphan kept at $orphan for manual cleanup (never deleted)"

  if [[ "$enum_failed" -ne 0 ]]; then
    die "$EXIT_OTHER" "failed to enumerate files in $orphan; orphan kept"
  fi
  if [[ "$copy_failed" -ne 0 ]]; then
    die "$EXIT_OTHER" "reconcile copy failed for ${failed_rel}; orphan kept at $orphan"
  fi
  clear_pending_orphan
}

prepare_mountpoint() {
  local stamp orphan
  if [[ -e "$MP" ]] && [[ ! -d "$MP" ]]; then
    die "$EXIT_OTHER" "$MP exists and is not a directory"
  fi
  if [[ -d "$MP" ]] && ! is_mounted; then
    if is_path_mounted; then
      die "$EXIT_OTHER" "refusing to move $MP aside; it is listed in $(mounts_table)"
    fi
    if [[ -n "$(ls -A "$MP" 2>/dev/null || true)" ]]; then
      stamp="$(date +%Y%m%d-%H%M%S)"
      orphan="${MP}.orphan-${stamp}"
      if [[ -e "$orphan" ]]; then
        die "$EXIT_OTHER" "orphan destination already exists: $orphan"
      fi
      # Re-check immediately before mv so a live mount is never moved.
      if is_mounted || is_path_mounted; then
        die "$EXIT_OTHER" "refusing to move $MP aside; it is listed in $(mounts_table)"
      fi
      if ! mv -- "$MP" "$orphan"; then
        die "$EXIT_OTHER" "failed to move non-empty $MP to $orphan"
      fi
      ORPHAN_DIR="$orphan"
      write_pending_orphan "$orphan"
      note "moved non-empty unmounted directory to $orphan"
    fi
  fi
  mkdir -p "$MP" || die "$EXIT_OTHER" "failed to create mountpoint $MP"
  chmod 755 "$MP" || true
}

allow_other_args() {
  # user_allow_other in fuse.conf only permits the option; do not treat it as
  # consent to expose the bucket. Require BRAIN_ALLOW_OTHER=1.
  if [[ "$BRAIN_ALLOW_OTHER" != "1" ]]; then
    return 0
  fi
  if [[ -r /etc/fuse.conf ]] && grep -E -q '^[[:space:]]*user_allow_other\b' /etc/fuse.conf; then
    log "BRAIN_ALLOW_OTHER=1: passing -o allow_other"
    printf '%s\n' -o allow_other
    return 0
  fi
  err "BRAIN_ALLOW_OTHER=1 but /etc/fuse.conf does not set user_allow_other; mounting without allow_other"
}

start_mount() {
  local -a cmd extra
  extra=()
  while IFS= read -r line; do
    [[ -n "$line" ]] && extra+=("$line")
  done < <(allow_other_args)

  mkdir -p "$STATE"
  cmd=(
    "$TFS_BIN"
    --endpoint "$AWS_ENDPOINT_URL_S3"
    --region "$AWS_REGION"
    --uid "$(id -u)"
    --gid "$(id -g)"
    --no-specials
    --memory-limit 256
    --no-log-color
  )
  if [[ ${#extra[@]} -gt 0 ]]; then
    cmd+=("${extra[@]}")
  fi
  cmd+=(--log-file "$STATE/tigrisfs.log" --log-level warn)
  cmd+=("$BRAIN_BUCKET" "$MP")

  log "mounting bucket at $MP"
  # Export credentials in a subshell (never pass them as argv to env).
  # New session + closed stdio: bashrc/tool-runner exits must not hang on FDs
  # or SIGHUP the FUSE daemon.
  # Unset OP_SERVICE_ACCOUNT_TOKEN so the daemon environ does not hold it.
  # Close fd 9 so a surviving tigrisfs cannot keep the flock after we exit.
  if ! (
    exec 9>&-
    export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ENDPOINT_URL_S3 AWS_REGION
    unset OP_SERVICE_ACCOUNT_TOKEN
    if command -v setsid >/dev/null 2>&1; then
      setsid "${cmd[@]}" </dev/null >/dev/null 2>&1 9>&-
    else
      nohup "${cmd[@]}" </dev/null >/dev/null 2>&1 9>&-
    fi
  ); then
    die "$EXIT_FUSE" "tigrisfs failed to start (see $STATE/tigrisfs.log)"
  fi
  record_version
}

wait_for_mount() {
  local n
  n=0
  while [[ "$n" -lt 20 ]]; do
    if is_mounted && timeout 10 ls "$MP" >/dev/null 2>&1; then
      return 0
    fi
    n=$((n + 1))
    sleep 1
  done
  return 1
}

# --- main ---

if [[ -z "${BRAIN_TEST_PROC_MOUNTS:-}" ]] && ! [[ -r /proc/mounts ]]; then
  die "$EXIT_OTHER" "/proc/mounts is not readable"
fi
if [[ -n "${BRAIN_TEST_PROC_MOUNTS:-}" ]] && ! [[ -r "$BRAIN_TEST_PROC_MOUNTS" ]]; then
  die "$EXIT_OTHER" "BRAIN_TEST_PROC_MOUNTS is not readable"
fi

if fast_path && [[ ! -f "$STATE/pending-orphan" ]]; then
  log "already mounted at $MP"
  exit "$EXIT_OK"
fi

# Only when a mount is about to happen, not on a later use of a healthy mount.
check_release_version

mkdir -p "$STATE" || die "$EXIT_OTHER" "failed to create $STATE"
exec 9>"$STATE/lock"
if ! flock -w 120 9; then
  die "$EXIT_OTHER" "could not acquire lock ${STATE}/lock within 120s; held by: $(lock_holders)"
fi

if fast_path && [[ ! -f "$STATE/pending-orphan" ]]; then
  log "already mounted at $MP"
  exit "$EXIT_OK"
fi

# Healthy mount with a leftover orphan: retry reconcile only (do not remount).
if fast_path; then
  record_version
  reconcile_orphan
  log "ready at $MP"
  exit "$EXIT_OK"
fi

record_version
load_credentials
check_fuse
ensure_tigrisfs
cleanup_dead_mount
prepare_mountpoint
start_mount

if ! wait_for_mount; then
  record_version
  if [[ -n "${ORPHAN_DIR:-}" ]]; then
    note "mount failed; orphan kept at $ORPHAN_DIR"
  fi
  die "$EXIT_FUSE" "timed out waiting for FUSE mount at $MP"
fi
record_version

if [[ -z "${BRAIN_TEST_PROC_MOUNTS:-}" ]] && command -v mountpoint >/dev/null 2>&1; then
  if ! mountpoint -q "$MP"; then
    die "$EXIT_FUSE" "mountpoint -q $MP failed after tigrisfs start"
  fi
elif ! is_mounted; then
  die "$EXIT_FUSE" "$MP is not a fuse mount in $(mounts_table)"
fi

if ! timeout 10 ls "$MP" >/dev/null 2>&1; then
  die "$EXIT_FUSE" "mounted but ls $MP failed"
fi

if ! rw_check; then
  die "$EXIT_RW" "mounted but read-write check failed at $MP"
fi

reconcile_orphan

log "ready at $MP"
exit "$EXIT_OK"
