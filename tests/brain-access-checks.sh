#!/usr/bin/env bash
# Lock, credential-trim, and install checks. No real Tigris credentials.
# tigrisfs and op are stubs that leave long-lived children, like op daemon.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT_DIR="$ROOT/grok-greppable-brain/skills/brain-access/scripts"
AUTOMOUNT="$SCRIPT_DIR/brain-automount.sh"
INSTALL="$SCRIPT_DIR/install.sh"

if [[ ! -f "$AUTOMOUNT" || ! -f "$INSTALL" ]]; then
  printf 'missing scripts under %s\n' "$SCRIPT_DIR" >&2
  exit 1
fi

# Synthetic fixture values. Never commit sample keys, bucket names, or ids.
rand_id() {
  python3 -c 'import secrets; print(secrets.token_hex(8), end="")'
}
FIX_KEY="$(rand_id)"
FIX_SECRET="$(rand_id)"
FIX_BUCKET="b$(rand_id)"
FIX_TOKEN="$(rand_id)"
FIX_VAULT="v$(rand_id)"
FIX_ITEM="i$(rand_id)"
FIX_ENDPOINT="https://e$(rand_id).invalid"
FIX_REGION="r$(rand_id)"
AMB_KEY="$(rand_id)"
AMB_SECRET="$(rand_id)"
AMB_BUCKET="b$(rand_id)"
AMB_ENDPOINT="https://a$(rand_id).invalid"
AMB_REGION="r$(rand_id)"
export FIX_KEY FIX_SECRET FIX_BUCKET FIX_TOKEN FIX_VAULT FIX_ITEM \
  FIX_ENDPOINT FIX_REGION AMB_KEY AMB_SECRET AMB_BUCKET AMB_ENDPOINT AMB_REGION

pids=()
track() {
  pids+=("$1")
}
cleanup() {
  local p
  for p in "${pids[@]+"${pids[@]}"}"; do
    kill "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
}
trap cleanup EXIT

pass() {
  printf 'ok: %s\n' "$1"
}

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

assert_no_secrets() {
  local file="$1" needle
  if [[ ! -f "$file" ]]; then
    return 0
  fi
  for needle in "$FIX_KEY" "$FIX_SECRET" "$FIX_TOKEN" "$AMB_KEY" "$AMB_SECRET"; do
    if grep -F -e "$needle" "$file" >/dev/null; then
      fail "secret-like value appeared in $file"
    fi
  done
}

assert_lock_free() {
  local lock="$1"
  local out rest
  if [[ ! -e "$lock" ]]; then
    return 0
  fi
  if lsof "$lock" >/dev/null 2>&1; then
    lsof "$lock" >&2 || true
    fail "lsof still sees $lock"
  fi
  out="$(fuser "$lock" 2>&1 || true)"
  rest="${out#*:}"
  if [[ "$out" == *:* && "$rest" =~ [0-9] ]]; then
    printf 'fuser: %s\n' "$out" >&2
    fail "fuser still sees $lock"
  fi
}

write_curl_stub() {
  local path="$1"
  cat > "$path" <<'EOF'
#!/bin/bash
printf 'curl-called\n' >> "${BRAIN_STUB_DIR:-/tmp}/curl.log"
exit 1
EOF
  chmod 755 "$path"
}

write_op_stub() {
  local path="$1"
  cat > "$path" <<'EOF'
#!/bin/bash
set -u
dir="${BRAIN_STUB_DIR:?}"
if [[ "${1:-}" == "--daemon" ]]; then
  trap '' HUP
  if [[ -e /proc/$$/fd/9 ]]; then
    printf '%s\n' open > "$dir/op-fd9"
  else
    printf '%s\n' closed > "$dir/op-fd9"
  fi
  printf '%s\n' "$$" > "$dir/op.pid"
  exec sleep 180
fi
if [[ ! -f "$dir/op.pid" ]]; then
  setsid "$0" --daemon </dev/null >/dev/null 2>&1 &
  n=0
  while [[ "$n" -lt 40 ]]; do
    [[ -f "$dir/op.pid" ]] && break
    n=$((n + 1))
    sleep 0.05
  done
fi
case "${1:-}" in
  --version)
    printf '%s\n' "2.42.0"
    ;;
  whoami)
    exit 0
    ;;
  item)
    python3 - <<'PY' || exit 1
import json
import os
import sys

names = {
    "AWS_ACCESS_KEY_ID": ("BRAIN_EXPECT_KEY", "\n"),
    "AWS_SECRET_ACCESS_KEY": ("BRAIN_EXPECT_SECRET", "\r\n"),
    "BRAIN_BUCKET": ("BRAIN_EXPECT_BUCKET", "\r\n"),
    "AWS_ENDPOINT_URL_S3": ("BRAIN_EXPECT_ENDPOINT", "\r\n"),
    "AWS_REGION": ("BRAIN_EXPECT_REGION", "\r\n"),
}
fields = []
for label, (src, suffix) in names.items():
    if src not in os.environ:
        sys.stderr.write("missing %s\n" % src)
        sys.exit(1)
    fields.append({"label": label, "value": os.environ[src] + suffix})
json.dump({"fields": fields}, sys.stdout)
PY
    ;;
  *)
    exit 0
    ;;
esac
EOF
  chmod 755 "$path"
}

write_tfs_stub() {
  local path="$1"
  cat > "$path" <<'EOF'
#!/bin/bash
# Ignore SIGHUP before forking so the child survives the parent's exit.
trap '' HUP
if [[ "${1:-}" != "--daemon" ]]; then
  "$0" --daemon "$@" </dev/null >/dev/null 2>&1 &
  exit 0
fi
shift
dir="${BRAIN_STUB_DIR:?}"
if [[ -e /proc/$$/fd/9 ]]; then
  printf '%s\n' open > "$dir/tfs-fd9"
else
  printf '%s\n' closed > "$dir/tfs-fd9"
fi
printf '%s\n' "$$" > "$dir/tfs.pid"
bad=""
mp=""
if [[ "$#" -lt 2 ]]; then
  bad="${bad} args"
else
  argv=("$@")
  n=${#argv[@]}
  bucket_arg="${argv[$((n - 2))]}"
  mp="${argv[$((n - 1))]}"
  if [[ "$bucket_arg" != "${BRAIN_EXPECT_BUCKET:-}" ]]; then
    bad="${bad} bucket-arg"
  fi
fi
if [[ "${BRAIN_BUCKET:-}" != "${BRAIN_EXPECT_BUCKET:-}" ]]; then
  bad="${bad} bucket-env"
fi
if [[ "${AWS_ACCESS_KEY_ID:-}" != "${BRAIN_EXPECT_KEY:-}" ]]; then
  bad="${bad} key"
fi
if [[ "${AWS_SECRET_ACCESS_KEY:-}" != "${BRAIN_EXPECT_SECRET:-}" ]]; then
  bad="${bad} secret"
fi
if [[ "${AWS_ENDPOINT_URL_S3:-}" != "${BRAIN_EXPECT_ENDPOINT:-}" ]]; then
  bad="${bad} endpoint"
fi
if [[ "${AWS_REGION:-}" != "${BRAIN_EXPECT_REGION:-}" ]]; then
  bad="${bad} region"
fi
if [[ -z "$bad" ]]; then
  printf '%s\n' trim=ok > "$dir/tfs-result"
else
  printf '%s\n' "trim=bad${bad}" > "$dir/tfs-result"
fi
if [[ -z "$bad" && -n "${BRAIN_TEST_PROC_MOUNTS:-}" && -n "$mp" ]]; then
  if [[ -n "${BRAIN_STUB_BUCKET:-}" && -d "${BRAIN_STUB_BUCKET}" ]]; then
    cp -a -- "${BRAIN_STUB_BUCKET}/." "$mp/"
  fi
  printf 'tigrisfs %s fuse.tigrisfs rw 0 0\n' "$mp" >> "${BRAIN_TEST_PROC_MOUNTS}"
fi
exec sleep 180
EOF
  chmod 755 "$path"
}

pin_tfs() {
  local bin="$1" ver hash
  ver="$(sed -n 's/^readonly TFS_VERSION="\([^"]*\)"$/\1/p' "$AUTOMOUNT")"
  [[ -n "$ver" ]] || fail "could not read TFS_VERSION"
  hash="$(sha256sum "$bin" | awk '{print $1}')"
  printf '%s %s\n' "$ver" "$hash" > "$bin.pin"
}

have_fuse=0
if [[ -r /dev/fuse && -w /dev/fuse ]] && command -v fusermount3 >/dev/null 2>&1; then
  have_fuse=1
fi
if [[ "$have_fuse" -ne 1 && "${REQUIRE_FUSE:-}" == "1" ]]; then
  fail "/dev/fuse is not usable"
fi

# --- --version does not mount, lock, or call op/curl ---
ver_home="$(mktemp -d)"
ver_stub="$(mktemp -d)"
cat > "$ver_stub/curl" <<'EOF'
#!/bin/sh
echo curl-called >&2
exit 99
EOF
cat > "$ver_stub/op" <<'EOF'
#!/bin/sh
echo op-called >&2
exit 99
EOF
chmod 755 "$ver_stub/curl" "$ver_stub/op"
ver_out="$(env -i HOME="$ver_home" PATH="$ver_stub:/usr/bin:/bin" bash "$AUTOMOUNT" --version 2>"$ver_home/err")"
[[ "$ver_out" == "dev" ]] || fail "--version printed ${ver_out}"
[[ ! -s "$ver_home/err" ]] || fail "--version wrote to stderr"
[[ ! -e "$ver_home/.cache/brain-automount/lock" ]] || fail "--version created the lock"
pass "--version"

# --- whitespace-only required fields exit 2 ---
empty_home="$(mktemp -d)"
empty_state="$(mktemp -d)"
set +e
env -i \
  HOME="$empty_home" \
  PATH="/usr/bin:/bin" \
  BRAIN_QUIET=1 \
  BRAIN_CACHE_DIR="$empty_state" \
  BRAIN_TOOLS_DIR="$empty_home/tools" \
  BRAIN_MOUNTPOINT="$empty_home/mnt" \
  AWS_ACCESS_KEY_ID="${FIX_KEY}"$'\n' \
  AWS_SECRET_ACCESS_KEY="${FIX_SECRET}"$'\r\n' \
  BRAIN_BUCKET=$'\n' \
  bash "$AUTOMOUNT" >"$empty_home/out" 2>"$empty_home/err"
empty_code=$?
set -e
[[ "$empty_code" -eq 2 ]] || fail "newline-only bucket exited ${empty_code}"
assert_no_secrets "$empty_home/out"
assert_no_secrets "$empty_home/err"
assert_lock_free "$empty_state/lock"
pass "empty bucket after trim exits 2"

# --- die() records the reason in tigrisfs.log even when stderr is discarded ---
die_home="$(mktemp -d)"
die_state="$(mktemp -d)"
set +e
env -i \
  HOME="$die_home" \
  PATH="/usr/bin:/bin" \
  BRAIN_QUIET=1 \
  BRAIN_CACHE_DIR="$die_state" \
  BRAIN_TOOLS_DIR="$die_home/tools" \
  BRAIN_MOUNTPOINT="$die_home/mnt" \
  bash "$AUTOMOUNT" >/dev/null 2>&1
die_code=$?
set -e
[[ "$die_code" -eq 2 ]] || fail "no credentials exited ${die_code}"
[[ -f "$die_state/tigrisfs.log" ]] || fail "die() did not create tigrisfs.log"
grep -q "brain-automount version" "$die_state/tigrisfs.log" \
  || fail "log missing version line"
grep -q "no credentials" "$die_state/tigrisfs.log" \
  || fail "die() did not log the failure reason"
grep -E -q 'brain-automount: [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z no credentials' \
  "$die_state/tigrisfs.log" || fail "die() log line was not timestamped"
assert_no_secrets "$die_state/tigrisfs.log"
assert_lock_free "$die_state/lock"
pass "die() logs timestamped reason to tigrisfs.log"

# Unwritable STATE: die() must still exit with its code (logging is best-effort).
nowrite_home="$(mktemp -d)"
nowrite_state="$(mktemp -d)/not-a-dir"
: > "$nowrite_state"
set +e
env -i \
  HOME="$nowrite_home" \
  PATH="/usr/bin:/bin" \
  BRAIN_QUIET=1 \
  BRAIN_CACHE_DIR="$nowrite_state" \
  BRAIN_TOOLS_DIR="$nowrite_home/tools" \
  BRAIN_MOUNTPOINT="$nowrite_home/mnt" \
  bash "$AUTOMOUNT" >/dev/null 2>&1
nowrite_code=$?
set -e
[[ "$nowrite_code" -eq 6 ]] || fail "unwritable STATE exited ${nowrite_code}"
pass "die() exits cleanly when STATE is not writable"

# --- install.sh: release download, refuse dev, --local, atomic replace ---
install_home="$(mktemp -d)"
install_stub="$(mktemp -d)"
cat > "$install_stub/curl" <<EOF
#!/bin/bash
out=""
prev=""
for arg in "\$@"; do
  if [[ "\$prev" == "-o" ]]; then
    out="\$arg"
  fi
  prev="\$arg"
done
if [[ -z "\$out" ]]; then
  echo "curl stub: missing -o" >&2
  exit 1
fi
case "\${FAKE_CURL_MODE:-fail}" in
  good)
    sed 's/^BRAIN_AUTOMOUNT_VERSION="dev"\$/BRAIN_AUTOMOUNT_VERSION="2026.12.11.1"/' "$AUTOMOUNT" > "\$out"
    ;;
  dev)
    cp -- "$AUTOMOUNT" "\$out"
    ;;
  garbage)
    printf '%s\n' 'this is not a script (' > "\$out"
    ;;
  *)
    exit 1
    ;;
esac
EOF
chmod 755 "$install_stub/curl"

run_install() {
  env -i \
    HOME="$install_home" \
    PATH="$install_stub:/usr/bin:/bin" \
    FAKE_CURL_MODE="$1" \
    bash "$INSTALL" >"$install_home/out" 2>"$install_home/err"
}

run_install good
installed="$install_home/.local/share/brain-access/brain-automount.sh"
[[ "$(bash "$installed" --version)" == "2026.12.11.1" ]] || fail "downloaded version"
grep -q '2026.12.11.1' "$install_home/out" || fail "install did not print the version"
assert_no_secrets "$install_home/out"
assert_no_secrets "$install_home/err"
sum1="$(sha256sum "$installed" | awk '{print $1}')"
pass "install release stand-in"

set +e
run_install dev
dev_code=$?
set -e
[[ "$dev_code" -ne 0 ]] || fail "dev download was installed"
[[ "$(sha256sum "$installed" | awk '{print $1}')" == "$sum1" ]] || fail "dev download changed the install"
grep -q 'refusing to install version dev' "$install_home/err" || fail "missing dev refusal"
pass "refuse dev"

set +e
run_install garbage
garbage_code=$?
set -e
[[ "$garbage_code" -ne 0 ]] || fail "garbage download was installed"
[[ "$(sha256sum "$installed" | awk '{print $1}')" == "$sum1" ]] || fail "garbage download changed the install"
pass "refuse bad download"

set +e
run_install fail
fail_code=$?
set -e
[[ "$fail_code" -ne 0 ]] || fail "curl failure still installed"
[[ "$(sha256sum "$installed" | awk '{print $1}')" == "$sum1" ]] || fail "curl failure changed the install"
pass "download failure leaves install"

pipe_home="$(mktemp -d)"
set +e
env -i HOME="$pipe_home" PATH="/usr/bin:/bin" bash -s -- --local < "$INSTALL" \
  >"$pipe_home/out" 2>"$pipe_home/err"
pipe_code=$?
set -e
[[ "$pipe_code" -eq 1 ]] || fail "piped --local exited ${pipe_code}"
grep -q 'requires running install.sh from a file' "$pipe_home/err" \
  || fail "piped --local missing message"
[[ ! -e "$pipe_home/.local/share/brain-access/brain-automount.sh" ]] \
  || fail "piped --local installed a script"
pass "piped --local refuses"

local_home="$(mktemp -d)"
env -i HOME="$local_home" PATH="/usr/bin:/bin" bash "$INSTALL" --local >"$local_home/out" 2>"$local_home/err"
local_installed="$local_home/.local/share/brain-access/brain-automount.sh"
[[ "$(bash "$local_installed" --version)" == "dev" ]] || fail "--local version"
grep -q 'version dev' "$local_home/err" || fail "--local did not warn"
grep -q 'version dev' "$local_home/out" || fail "--local did not print dev"
holder_log="$(mktemp)"
bash -c 'exec 3<"$1"; sleep 40' bash "$local_installed" >"$holder_log" 2>&1 &
holder=$!
track "$holder"
sleep 0.2
inode1="$(stat -c %i "$local_installed")"
env -i HOME="$local_home" PATH="/usr/bin:/bin" bash "$INSTALL" --local >"$local_home/out2" 2>"$local_home/err2"
inode2="$(stat -c %i "$local_installed")"
[[ "$inode1" != "$inode2" ]] || fail "reinstall did not replace the directory entry"
kill -0 "$holder" || fail "open script was killed by reinstall"
[[ -r "/proc/$holder/fd/3" ]] || fail "old script inode was not kept open"
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
live="$(mktemp -d)/sleep"
cp /bin/sleep "$live"
"$live" 40 &
live_pid=$!
track "$live_pid"
env -i HOME="$local_home" PATH="/usr/bin:/bin" bash "$INSTALL" --local >/dev/null
kill -0 "$live_pid" || fail "background process died during install"
kill "$live_pid" 2>/dev/null || true
wait "$live_pid" 2>/dev/null || true
pass "install --local and atomic replace"

# --- inherited lock: long-lived op and tigrisfs must not keep fd 9 ---
run_mount() {
  local label="$1" mode="$2" bucket_suffix="$3"
  local work stub tools state mp err out code
  work="$(mktemp -d)"
  mkdir -p "$work/home"
  stub="$work/stub"
  tools="$work/tools"
  state="$work/state"
  mp="$work/mnt"
  mkdir -p "$stub" "$tools/bin" "$mp"
  printf '1\n' > "$stub/curl.log"
  : > "$stub/curl.log"
  write_curl_stub "$stub/curl"
  write_op_stub "$stub/op"
  write_tfs_stub "$tools/bin/tigrisfs"
  pin_tfs "$tools/bin/tigrisfs"
  err="$work/err"
  out="$work/out"
  set +e
  if [[ "$mode" == "op" ]]; then
    env -i \
      HOME="$work/home" \
      PATH="$stub:/usr/bin:/bin" \
      BRAIN_QUIET=0 \
      BRAIN_CACHE_DIR="$state" \
      BRAIN_TOOLS_DIR="$tools" \
      BRAIN_MOUNTPOINT="$mp" \
      BRAIN_STUB_DIR="$stub" \
      BRAIN_EXPECT_BUCKET="$FIX_BUCKET" \
      BRAIN_EXPECT_KEY="$FIX_KEY" \
      BRAIN_EXPECT_SECRET="$FIX_SECRET" \
      BRAIN_EXPECT_ENDPOINT="$FIX_ENDPOINT" \
      BRAIN_EXPECT_REGION="$FIX_REGION" \
      OP_SERVICE_ACCOUNT_TOKEN="$FIX_TOKEN" \
      BRAIN_OP_VAULT="$FIX_VAULT" \
      BRAIN_OP_ITEM="$FIX_ITEM" \
      AWS_ACCESS_KEY_ID="${AMB_KEY}"$'\n' \
      AWS_SECRET_ACCESS_KEY="${AMB_SECRET}"$'\r\n' \
      AWS_ENDPOINT_URL_S3="${AMB_ENDPOINT}"$'\n' \
      AWS_REGION="${AMB_REGION}"$'\r\n' \
      BRAIN_BUCKET="${AMB_BUCKET}"$'\n' \
      bash "$AUTOMOUNT" >"$out" 2>"$err"
  else
    env -i \
      HOME="$work/home" \
      PATH="$stub:/usr/bin:/bin" \
      BRAIN_QUIET=0 \
      BRAIN_CACHE_DIR="$state" \
      BRAIN_TOOLS_DIR="$tools" \
      BRAIN_MOUNTPOINT="$mp" \
      BRAIN_STUB_DIR="$stub" \
      BRAIN_EXPECT_BUCKET="$FIX_BUCKET" \
      BRAIN_EXPECT_KEY="$FIX_KEY" \
      BRAIN_EXPECT_SECRET="$FIX_SECRET" \
      BRAIN_EXPECT_ENDPOINT="$FIX_ENDPOINT" \
      BRAIN_EXPECT_REGION="$FIX_REGION" \
      AWS_ACCESS_KEY_ID="${FIX_KEY}"$'\n' \
      AWS_SECRET_ACCESS_KEY="${FIX_SECRET}"$'\r\n' \
      AWS_ENDPOINT_URL_S3="${FIX_ENDPOINT}"$'\n' \
      AWS_REGION="${FIX_REGION}"$'\r\n' \
      BRAIN_BUCKET="$bucket_suffix" \
      bash "$AUTOMOUNT" >"$out" 2>"$err"
  fi
  code=$?
  set -e
  assert_no_secrets "$out"
  assert_no_secrets "$err"
  assert_no_secrets "$state/tigrisfs.log"
  grep -q "could not reach GitHub releases; mounting installed version dev" "$err" \
    || fail "$label version check blocked or did not warn"
  grep -q curl-called "$stub/curl.log" || fail "$label did not check the release"
  if [[ "$code" -eq 6 ]]; then
    fail "$label first mount exited 6"
  fi
  if [[ "$have_fuse" -eq 1 && "$code" -ne 4 ]]; then
    printf 'stderr:\n' >&2
    cat "$err" >&2 || true
    fail "$label first mount exited ${code} (expected 4)"
  fi
  if [[ "$have_fuse" -eq 1 ]]; then
    [[ -f "$stub/tfs-result" ]] || fail "$label did not start tigrisfs"
    [[ "$(cat "$stub/tfs-result")" == "trim=ok" ]] || fail "$label $(cat "$stub/tfs-result")"
    [[ "$(cat "$stub/tfs-fd9")" == "closed" ]] || fail "$label tigrisfs inherited fd 9"
    tfs_pid="$(cat "$stub/tfs.pid")"
    kill -0 "$tfs_pid" || fail "$label tigrisfs child died"
    track "$tfs_pid"
    [[ ! -e "/proc/$tfs_pid/fd/9" ]] || fail "$label tigrisfs fd 9 still open"
  fi
  if [[ "$mode" == "op" ]]; then
    [[ -f "$stub/op.pid" ]] || fail "$label did not start op daemon"
    [[ "$(cat "$stub/op-fd9")" == "closed" ]] || fail "$label op daemon inherited fd 9"
    op_pid="$(cat "$stub/op.pid")"
    kill -0 "$op_pid" || fail "$label op daemon died"
    track "$op_pid"
    [[ ! -e "/proc/$op_pid/fd/9" ]] || fail "$label op daemon fd 9 still open"
  fi
  grep -q "brain-automount version dev" "$state/tigrisfs.log" || fail "$label log missing version"
  grep -q "version dev" "$err" || fail "$label stderr missing version"
  assert_lock_free "$state/lock"
  # Second mount immediately. A leaked flock waits 120s and exits 6.
  set +e
  if [[ "$mode" == "op" ]]; then
    timeout 90 env -i \
      HOME="$work/home" \
      PATH="$stub:/usr/bin:/bin" \
      BRAIN_QUIET=0 \
      BRAIN_CACHE_DIR="$state" \
      BRAIN_TOOLS_DIR="$tools" \
      BRAIN_MOUNTPOINT="$mp" \
      BRAIN_STUB_DIR="$stub" \
      BRAIN_EXPECT_BUCKET="$FIX_BUCKET" \
      BRAIN_EXPECT_KEY="$FIX_KEY" \
      BRAIN_EXPECT_SECRET="$FIX_SECRET" \
      BRAIN_EXPECT_ENDPOINT="$FIX_ENDPOINT" \
      BRAIN_EXPECT_REGION="$FIX_REGION" \
      OP_SERVICE_ACCOUNT_TOKEN="$FIX_TOKEN" \
      BRAIN_OP_VAULT="$FIX_VAULT" \
      BRAIN_OP_ITEM="$FIX_ITEM" \
      bash "$AUTOMOUNT" >"$work/out2" 2>"$work/err2"
  else
    timeout 90 env -i \
      HOME="$work/home" \
      PATH="$stub:/usr/bin:/bin" \
      BRAIN_QUIET=0 \
      BRAIN_CACHE_DIR="$state" \
      BRAIN_TOOLS_DIR="$tools" \
      BRAIN_MOUNTPOINT="$mp" \
      BRAIN_STUB_DIR="$stub" \
      BRAIN_EXPECT_BUCKET="$FIX_BUCKET" \
      BRAIN_EXPECT_KEY="$FIX_KEY" \
      BRAIN_EXPECT_SECRET="$FIX_SECRET" \
      BRAIN_EXPECT_ENDPOINT="$FIX_ENDPOINT" \
      BRAIN_EXPECT_REGION="$FIX_REGION" \
      AWS_ACCESS_KEY_ID="$FIX_KEY" \
      AWS_SECRET_ACCESS_KEY="$FIX_SECRET" \
      AWS_ENDPOINT_URL_S3="$FIX_ENDPOINT" \
      AWS_REGION="$FIX_REGION" \
      BRAIN_BUCKET="$FIX_BUCKET" \
      bash "$AUTOMOUNT" >"$work/out2" 2>"$work/err2"
  fi
  code=$?
  set -e
  if [[ "$code" -eq 6 || "$code" -eq 124 ]]; then
    cat "$work/err2" >&2 || true
    fail "$label second mount exited ${code}"
  fi
  assert_no_secrets "$work/out2"
  assert_no_secrets "$work/err2"
  assert_lock_free "$state/lock"
  if [[ -f "$stub/tfs.pid" ]]; then
    track "$(cat "$stub/tfs.pid")"
  fi
  if [[ -f "$stub/op.pid" ]]; then
    track "$(cat "$stub/op.pid")"
  fi
  pass "$label"
}

if [[ "$have_fuse" -eq 1 ]]; then
  run_mount "bucket lf" env "${FIX_BUCKET} "$'\n'
  run_mount "bucket crlf via op" op ""
else
  printf 'note: /dev/fuse unavailable; skipped tigrisfs mount checks\n'
fi

# Background ~/.bashrc hook (interactive stdin is a tty).
if [[ "$have_fuse" -eq 1 ]]; then
  hook_home="$(mktemp -d)"
  env -i HOME="$hook_home" PATH="/usr/bin:/bin" bash "$INSTALL" --local >/dev/null
  hook_work="$(mktemp -d)"
  hook_stub="$hook_work/stub"
  hook_tools="$hook_work/tools"
  hook_state="$hook_work/state"
  hook_mp="$hook_work/mnt"
  mkdir -p "$hook_stub" "$hook_tools/bin" "$hook_mp" "$hook_home"
  : > "$hook_stub/curl.log"
  write_curl_stub "$hook_stub/curl"
  write_op_stub "$hook_stub/op"
  write_tfs_stub "$hook_tools/bin/tigrisfs"
  pin_tfs "$hook_tools/bin/tigrisfs"
  BRAIN_TEST_AUTOMOUNT="$AUTOMOUNT" \
    BRAIN_TEST_HOME="$hook_home" \
    BRAIN_TEST_PATH="$hook_stub:/usr/bin:/bin" \
    BRAIN_TEST_STATE="$hook_state" \
    BRAIN_TEST_TOOLS="$hook_tools" \
    BRAIN_TEST_MP="$hook_mp" \
    BRAIN_TEST_STUB="$hook_stub" \
    python3 - <<'PY'
import os
import select
import time
import pty

home = os.environ["BRAIN_TEST_HOME"]
env = {
    "HOME": home,
    "PATH": os.environ["BRAIN_TEST_PATH"],
    "TERM": "xterm",
    "BRAIN_QUIET": "0",
    "BRAIN_CACHE_DIR": os.environ["BRAIN_TEST_STATE"],
    "BRAIN_TOOLS_DIR": os.environ["BRAIN_TEST_TOOLS"],
    "BRAIN_MOUNTPOINT": os.environ["BRAIN_TEST_MP"],
    "BRAIN_STUB_DIR": os.environ["BRAIN_TEST_STUB"],
    "BRAIN_EXPECT_BUCKET": os.environ["FIX_BUCKET"],
    "BRAIN_EXPECT_KEY": os.environ["FIX_KEY"],
    "BRAIN_EXPECT_SECRET": os.environ["FIX_SECRET"],
    "BRAIN_EXPECT_ENDPOINT": os.environ["FIX_ENDPOINT"],
    "BRAIN_EXPECT_REGION": os.environ["FIX_REGION"],
    "AWS_ACCESS_KEY_ID": os.environ["FIX_KEY"] + "\n",
    "AWS_SECRET_ACCESS_KEY": os.environ["FIX_SECRET"] + "\r\n",
    "AWS_ENDPOINT_URL_S3": os.environ["FIX_ENDPOINT"] + "\n",
    "AWS_REGION": os.environ["FIX_REGION"] + "\r\n",
    "BRAIN_BUCKET": os.environ["FIX_BUCKET"] + "\r\n",
}
master, slave = pty.openpty()
pid = os.fork()
if pid == 0:
    os.close(master)
    os.setsid()
    os.dup2(slave, 0)
    os.dup2(slave, 1)
    os.dup2(slave, 2)
    if slave > 2:
        os.close(slave)
    os.execvpe("bash", ["bash", "-i"], env)
os.close(slave)
deadline = time.time() + 60
log = os.path.join(env["BRAIN_CACHE_DIR"], "tigrisfs.log")
ready = False
while time.time() < deadline:
    readable, _, _ = select.select([master], [], [], 0.2)
    if readable:
        try:
            os.read(master, 4096)
        except OSError:
            break
    text = ""
    if os.path.exists(log):
        text = open(log, encoding="utf-8", errors="replace").read()
    alive = False
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        try:
            cmd = open(f"/proc/{name}/cmdline", "rb").read().replace(b"\x00", b" ")
        except OSError:
            continue
        if b"brain-automount.sh" in cmd:
            alive = True
            break
    if "brain-automount version dev" in text and not alive:
        ready = True
        break
try:
    os.write(master, b"exit\n")
except OSError:
    pass
os.close(master)
try:
    os.waitpid(pid, 0)
except ChildProcessError:
    pass
if not ready:
    raise SystemExit("bashrc hook did not finish a background mount")
PY
  [[ -f "$hook_stub/tfs-result" ]] || fail "bashrc hook did not start tigrisfs"
  [[ "$(cat "$hook_stub/tfs-result")" == "trim=ok" ]] || fail "bashrc hook $(cat "$hook_stub/tfs-result")"
  [[ "$(cat "$hook_stub/tfs-fd9")" == "closed" ]] || fail "bashrc hook tigrisfs inherited fd 9"
  hook_tfs="$(cat "$hook_stub/tfs.pid")"
  kill -0 "$hook_tfs" || fail "bashrc hook tigrisfs died"
  track "$hook_tfs"
  assert_lock_free "$hook_state/lock"
  set +e
  timeout 90 env -i \
    HOME="$hook_home" \
    PATH="$hook_stub:/usr/bin:/bin" \
    BRAIN_QUIET=0 \
    BRAIN_CACHE_DIR="$hook_state" \
    BRAIN_TOOLS_DIR="$hook_tools" \
    BRAIN_MOUNTPOINT="$hook_mp" \
    BRAIN_STUB_DIR="$hook_stub" \
    BRAIN_EXPECT_BUCKET="$FIX_BUCKET" \
    BRAIN_EXPECT_KEY="$FIX_KEY" \
    BRAIN_EXPECT_SECRET="$FIX_SECRET" \
    BRAIN_EXPECT_ENDPOINT="$FIX_ENDPOINT" \
    BRAIN_EXPECT_REGION="$FIX_REGION" \
    AWS_ACCESS_KEY_ID="$FIX_KEY" \
    AWS_SECRET_ACCESS_KEY="$FIX_SECRET" \
    AWS_ENDPOINT_URL_S3="$FIX_ENDPOINT" \
    AWS_REGION="$FIX_REGION" \
    BRAIN_BUCKET="$FIX_BUCKET" \
    bash "$AUTOMOUNT" >"$hook_work/out" 2>"$hook_work/err"
  hook_code=$?
  set -e
  if [[ "$hook_code" -eq 6 || "$hook_code" -eq 124 ]]; then
    fail "mount after bashrc hook exited ${hook_code}"
  fi
  assert_no_secrets "$hook_work/out"
  assert_no_secrets "$hook_work/err"
  assert_lock_free "$hook_state/lock"
  if [[ -f "$hook_stub/tfs.pid" ]]; then
    track "$(cat "$hook_stub/tfs.pid")"
  fi
  pass "bashrc background hook"
fi

# --- orphan self-heal: fake FUSE via BRAIN_TEST_PROC_MOUNTS and a tigrisfs stub ---
write_cp_fail_once() {
  local path="$1"
  cat > "$path" <<'EOF'
#!/bin/bash
set -u
src=""
for arg in "$@"; do
  case "$arg" in
    --) continue ;;
    -*) continue ;;
    *)
      src="$arg"
      break
      ;;
  esac
done
dest="${!#}"
if [[ -n "${BRAIN_FAIL_COPY_SRC_SUFFIX:-}" && -n "$src" && "$src" == *"${BRAIN_FAIL_COPY_SRC_SUFFIX}" && ! -f "${BRAIN_STUB_DIR}/cp-failed" ]]; then
  printf 'PARTIAL-ONLY\n' > "$dest"
  : > "${BRAIN_STUB_DIR}/cp-failed"
  exit 1
fi
exec /usr/bin/cp "$@"
EOF
  chmod 755 "$path"
}

run_orphan_automount() {
  local work="$1"
  env -i \
    HOME="$work/home" \
    PATH="$work/stub:/usr/bin:/bin" \
    BRAIN_QUIET=0 \
    BRAIN_CACHE_DIR="$work/state" \
    BRAIN_TOOLS_DIR="$work/tools" \
    BRAIN_MOUNTPOINT="$work/mnt" \
    BRAIN_STUB_DIR="$work/stub" \
    BRAIN_STUB_BUCKET="$work/bucket" \
    BRAIN_TEST_PROC_MOUNTS="$work/proc-mounts" \
    BRAIN_FAIL_COPY_SRC_SUFFIX="${BRAIN_FAIL_COPY_SRC_SUFFIX:-}" \
    BRAIN_EXPECT_BUCKET="$FIX_BUCKET" \
    BRAIN_EXPECT_KEY="$FIX_KEY" \
    BRAIN_EXPECT_SECRET="$FIX_SECRET" \
    BRAIN_EXPECT_ENDPOINT="$FIX_ENDPOINT" \
    BRAIN_EXPECT_REGION="$FIX_REGION" \
    AWS_ACCESS_KEY_ID="$FIX_KEY" \
    AWS_SECRET_ACCESS_KEY="$FIX_SECRET" \
    AWS_ENDPOINT_URL_S3="$FIX_ENDPOINT" \
    AWS_REGION="$FIX_REGION" \
    BRAIN_BUCKET="$FIX_BUCKET" \
    bash "$AUTOMOUNT" >"$work/out" 2>"$work/err"
}

setup_orphan_work() {
  local work="$1"
  mkdir -p "$work/home" "$work/stub" "$work/tools/bin" "$work/state" "$work/bucket"
  : > "$work/proc-mounts"
  : > "$work/stub/curl.log"
  write_curl_stub "$work/stub/curl"
  write_op_stub "$work/stub/op"
  write_tfs_stub "$work/tools/bin/tigrisfs"
  pin_tfs "$work/tools/bin/tigrisfs"
}

if [[ "$have_fuse" -eq 1 ]]; then
  # Non-empty unmounted dir: move aside, mount stub bucket, copy only missing files.
  owork="$(mktemp -d)"
  setup_orphan_work "$owork"
  mkdir -p "$owork/mnt/dir"
  printf 'bucket-same\n' > "$owork/mnt/shared-same.txt"
  printf 'local-differs-in-size\n' > "$owork/mnt/shared-diff.txt"
  printf 'only-on-this-machine\n' > "$owork/mnt/local-only.txt"
  printf 'nested-local\n' > "$owork/mnt/dir/nested.txt"
  touch -d '2020-01-02 03:04:05' "$owork/mnt/local-only.txt"
  mkdir -p "$owork/bucket/dir"
  printf 'bucket-same\n' > "$owork/bucket/shared-same.txt"
  printf 'bucket\n' > "$owork/bucket/shared-diff.txt"
  printf 'from-bucket\n' > "$owork/bucket/bucket-only.txt"
  set +e
  run_orphan_automount "$owork"
  ocode=$?
  set -e
  assert_no_secrets "$owork/out"
  assert_no_secrets "$owork/err"
  [[ "$ocode" -eq 0 ]] || { cat "$owork/err" >&2; fail "orphan heal exited ${ocode}"; }
  orphans=( "$owork"/mnt.orphan-* )
  [[ ${#orphans[@]} -eq 1 && -d "${orphans[0]}" ]] || fail "expected one orphan directory"
  orphan="${orphans[0]}"
  grep -q "moved non-empty unmounted directory to ${orphan}" "$owork/err" \
    || fail "stderr missing orphan move"
  grep -q "moved non-empty unmounted directory to ${orphan}" "$owork/state/tigrisfs.log" \
    || fail "log missing orphan move"
  grep -q 'uploaded: local-only.txt' "$owork/err" || fail "did not list uploaded local-only.txt"
  grep -q 'uploaded: dir/nested.txt' "$owork/err" || fail "did not list uploaded dir/nested.txt"
  grep -q 'differed: shared-diff.txt' "$owork/err" || fail "did not list differed shared-diff.txt"
  if grep -q 'uploaded: shared-same.txt' "$owork/err"; then
    fail "uploaded a file that already existed in the bucket"
  fi
  if grep -q 'uploaded: shared-diff.txt' "$owork/err"; then
    fail "overwrote or uploaded a differing bucket file"
  fi
  [[ "$(cat "$owork/mnt/local-only.txt")" == "only-on-this-machine" ]] \
    || fail "missing local-only file was not copied"
  [[ "$(cat "$owork/mnt/dir/nested.txt")" == "nested-local" ]] \
    || fail "missing nested file was not copied"
  [[ "$(cat "$owork/mnt/shared-diff.txt")" == "bucket" ]] \
    || fail "differing file was overwritten"
  [[ "$(cat "$owork/mnt/shared-same.txt")" == "bucket-same" ]] \
    || fail "shared-same.txt changed"
  [[ "$(cat "$owork/mnt/bucket-only.txt")" == "from-bucket" ]] \
    || fail "bucket-only.txt missing after mount"
  [[ "$(stat -c %Y "$owork/mnt/local-only.txt")" == "$(stat -c %Y "$orphan/local-only.txt")" ]] \
    || fail "uploaded file did not keep timestamps"
  [[ -f "$orphan/local-only.txt" && -f "$orphan/shared-diff.txt" ]] \
    || fail "orphan was deleted or emptied"
  [[ ! -e "$owork/state/pending-orphan" ]] || fail "pending-orphan left after success"
  if [[ -f "$owork/stub/tfs.pid" ]]; then
    track "$(cat "$owork/stub/tfs.pid")"
  fi
  pass "non-empty unmounted dir orphans and reconciles"

  # Already mounted: leave the directory in place, do not start tigrisfs.
  mwork="$(mktemp -d)"
  setup_orphan_work "$mwork"
  mkdir -p "$mwork/mnt"
  printf 'keep-me\n' > "$mwork/mnt/existing.txt"
  printf 'tigrisfs %s fuse.tigrisfs rw 0 0\n' "$mwork/mnt" > "$mwork/proc-mounts"
  set +e
  run_orphan_automount "$mwork"
  mcode=$?
  set -e
  [[ "$mcode" -eq 0 ]] || { cat "$mwork/err" >&2; fail "mounted dir exited ${mcode}"; }
  [[ "$(cat "$mwork/mnt/existing.txt")" == "keep-me" ]] || fail "mounted dir contents changed"
  shopt -s nullglob
  mounted_orphans=( "$mwork"/mnt.orphan-* )
  shopt -u nullglob
  [[ ${#mounted_orphans[@]} -eq 0 ]] || fail "mounted dir was moved aside"
  [[ ! -f "$mwork/stub/tfs.pid" ]] || fail "already-mounted path started tigrisfs"
  grep -q "already mounted at $mwork/mnt" "$mwork/err" || fail "missing already-mounted message"
  pass "mounted dir is left untouched"

  # Empty unmounted dir: normal mount, no orphan.
  ework="$(mktemp -d)"
  setup_orphan_work "$ework"
  mkdir -p "$ework/mnt"
  printf 'from-bucket\n' > "$ework/bucket/only.txt"
  set +e
  run_orphan_automount "$ework"
  ecode=$?
  set -e
  [[ "$ecode" -eq 0 ]] || { cat "$ework/err" >&2; fail "empty dir exited ${ecode}"; }
  shopt -s nullglob
  empty_orphans=( "$ework"/mnt.orphan-* )
  shopt -u nullglob
  [[ ${#empty_orphans[@]} -eq 0 ]] || fail "empty dir created an orphan"
  [[ "$(cat "$ework/mnt/only.txt")" == "from-bucket" ]] || fail "empty dir did not receive bucket files"
  if grep -q 'moved non-empty' "$ework/err"; then
    fail "empty dir logged an orphan move"
  fi
  if [[ -f "$ework/stub/tfs.pid" ]]; then
    track "$(cat "$ework/stub/tfs.pid")"
  fi
  pass "empty dir mounts without an orphan"

  # Non-FUSE mount in the table: do not mv.
  nwork="$(mktemp -d)"
  setup_orphan_work "$nwork"
  mkdir -p "$nwork/mnt"
  printf 'stay\n' > "$nwork/mnt/stay.txt"
  printf '/dev/sda1 %s ext4 rw 0 0\n' "$nwork/mnt" > "$nwork/proc-mounts"
  set +e
  run_orphan_automount "$nwork"
  ncode=$?
  set -e
  [[ "$ncode" -eq 6 ]] || { cat "$nwork/err" >&2; fail "non-fuse mount exited ${ncode}"; }
  [[ -f "$nwork/mnt/stay.txt" ]] || fail "non-fuse mount directory was moved"
  grep -q "refusing to move $nwork/mnt aside" "$nwork/err" \
    || fail "non-fuse mount missing refusal"
  shopt -s nullglob
  norphans=( "$nwork"/mnt.orphan-* )
  shopt -u nullglob
  [[ ${#norphans[@]} -eq 0 ]] || fail "non-fuse mount created an orphan"
  pass "live non-fuse mount is not moved"

  # Reconcile copy failure keeps the orphan and exits 6.
  fwork="$(mktemp -d)"
  setup_orphan_work "$fwork"
  mkdir -p "$fwork/mnt"
  printf 'secret-local\n' > "$fwork/mnt/unreadable.txt"
  chmod 000 "$fwork/mnt/unreadable.txt"
  printf 'bucket\n' > "$fwork/bucket/ok.txt"
  set +e
  run_orphan_automount "$fwork"
  fcode=$?
  set -e
  chmod 644 "$fwork"/mnt.orphan-*/unreadable.txt 2>/dev/null || true
  [[ "$fcode" -eq 6 ]] || { cat "$fwork/err" >&2; fail "copy failure exited ${fcode}"; }
  shopt -s nullglob
  forphans=( "$fwork"/mnt.orphan-* )
  shopt -u nullglob
  [[ ${#forphans[@]} -eq 1 && -d "${forphans[0]}" ]] || fail "copy failure lost the orphan"
  [[ -f "${forphans[0]}/unreadable.txt" ]] || fail "copy failure deleted orphan file"
  grep -q "reconcile copy failed" "$fwork/err" || fail "copy failure missing message"
  grep -q "orphan kept at ${forphans[0]}" "$fwork/err" || fail "copy failure did not name orphan"
  [[ -f "$fwork/state/pending-orphan" ]] || fail "copy failure cleared pending-orphan"
  if [[ -f "$fwork/stub/tfs.pid" ]]; then
    track "$(cat "$fwork/stub/tfs.pid")"
  fi
  pass "reconcile copy failure keeps orphan and exits 6"

  # Partial cp must not publish dest; retry can finish the upload.
  pwork="$(mktemp -d)"
  setup_orphan_work "$pwork"
  write_cp_fail_once "$pwork/stub/cp"
  mkdir -p "$pwork/mnt"
  printf 'full-local-contents-here\n' > "$pwork/mnt/partial.txt"
  printf 'bucket\n' > "$pwork/bucket/ok.txt"
  BRAIN_FAIL_COPY_SRC_SUFFIX="/partial.txt"
  set +e
  run_orphan_automount "$pwork"
  pcode=$?
  set -e
  [[ "$pcode" -eq 6 ]] || { cat "$pwork/err" >&2; fail "partial copy exited ${pcode}"; }
  [[ ! -e "$pwork/mnt/partial.txt" ]] || fail "partial copy published a destination"
  shopt -s nullglob
  leftovers=( "$pwork"/mnt/.brain-orphan-copy.* )
  shopt -u nullglob
  [[ ${#leftovers[@]} -eq 0 ]] || fail "partial copy left a temp file on the mount"
  [[ -f "$pwork/state/pending-orphan" ]] || fail "partial copy cleared pending-orphan"
  set +e
  run_orphan_automount "$pwork"
  pcode2=$?
  set -e
  unset BRAIN_FAIL_COPY_SRC_SUFFIX
  [[ "$pcode2" -eq 0 ]] || { cat "$pwork/err" >&2; fail "partial copy retry exited ${pcode2}"; }
  [[ "$(cat "$pwork/mnt/partial.txt")" == "full-local-contents-here" ]] \
    || fail "retry did not publish the full orphan file"
  [[ ! -e "$pwork/state/pending-orphan" ]] || fail "retry left pending-orphan"
  if [[ -f "$pwork/stub/tfs.pid" ]]; then
    track "$(cat "$pwork/stub/tfs.pid")"
  fi
  pass "partial copy is not published and retry recovers"

  # Unreadable orphan subdirectory: find failure must exit 6 and keep pending.
  uwork="$(mktemp -d)"
  setup_orphan_work "$uwork"
  mkdir -p "$uwork/mnt/visible" "$uwork/mnt/locked/nested"
  printf 'see-me\n' > "$uwork/mnt/visible/a.txt"
  printf 'hidden\n' > "$uwork/mnt/locked/nested/b.txt"
  chmod 000 "$uwork/mnt/locked"
  printf 'bucket\n' > "$uwork/bucket/ok.txt"
  set +e
  run_orphan_automount "$uwork"
  ucode=$?
  set -e
  chmod 755 "$uwork/mnt/locked" 2>/dev/null || true
  shopt -s nullglob
  uorphans=( "$uwork"/mnt.orphan-* )
  shopt -u nullglob
  if [[ ${#uorphans[@]} -eq 1 ]]; then
    chmod 755 "${uorphans[0]}/locked" 2>/dev/null || true
  fi
  [[ "$ucode" -eq 6 ]] || { cat "$uwork/err" >&2; fail "unreadable orphan dir exited ${ucode}"; }
  grep -q "failed to enumerate files" "$uwork/err" || fail "unreadable dir missing enumerate message"
  [[ -f "$uwork/state/pending-orphan" ]] || fail "unreadable dir cleared pending-orphan"
  if [[ -f "$uwork/stub/tfs.pid" ]]; then
    track "$(cat "$uwork/stub/tfs.pid")"
  fi
  pass "unreadable orphan directory keeps pending and exits 6"
else
  printf 'note: /dev/fuse unavailable; skipped orphan self-heal checks\n'
fi

# Exit 6 names the process that still holds the lock. This waits out flock -w 120.
lock_work="$(mktemp -d)"
lock_state="$lock_work/state"
mkdir -p "$lock_state"
# exec the real sleep binary. A renamed copy breaks coreutils multi-call builds.
bash -c 'exec 9>"$1"; flock 9; exec sleep 400' bash "$lock_state/lock" &
lock_holder=$!
track "$lock_holder"
seen=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  seen="$(ps -p "$lock_holder" -o comm= 2>/dev/null || true)"
  seen="${seen// /}"
  [[ "$seen" == "sleep" ]] && break
  sleep 0.1
done
[[ "$seen" == "sleep" ]] || fail "lock holder did not become sleep (comm=${seen})"
lock_stub="$(mktemp -d)"
write_curl_stub "$lock_stub/curl"
printf '1\n' > "$lock_stub/curl.log"
: > "$lock_stub/curl.log"
mkdir -p "$lock_stub"
# BRAIN_STUB_DIR must exist before the failing curl stub appends.
export BRAIN_STUB_DIR="$lock_stub"
set +e
env -i \
  HOME="$lock_work/home" \
  PATH="$lock_stub:/usr/bin:/bin" \
  BRAIN_QUIET=1 \
  BRAIN_CACHE_DIR="$lock_state" \
  BRAIN_TOOLS_DIR="$lock_work/tools" \
  BRAIN_MOUNTPOINT="$lock_work/mnt" \
  BRAIN_STUB_DIR="$lock_stub" \
  bash "$AUTOMOUNT" >"$lock_work/out" 2>"$lock_work/err"
lock_code=$?
set -e
[[ "$lock_code" -eq 6 ]] || fail "held lock exited ${lock_code}"
grep -q "held by: ${lock_holder} (sleep)" "$lock_work/err" || fail "exit 6 did not name the holder"
assert_no_secrets "$lock_work/err"
assert_no_secrets "$lock_work/out"
pass "exit 6 names the lock holder"

pass "all brain-access checks"
