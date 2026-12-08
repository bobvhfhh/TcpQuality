#!/usr/bin/env bash
# C10/C11 离线回归：诊断包凭证排除与 rootfs 清理决策。
set -euo pipefail

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
CORE_SOURCE="$REPO_ROOT/runTcpQuality-core.sh"
ROOTFS_SOURCE="$REPO_ROOT/runTcpQuality-rootfs.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_equal() { [ "$1" = "$2" ] || fail "expected <$2>, got <$1>"; }

load_core() {
  source <(sed '/^bootstrap_nixos_environment /d; /^parse_args /,$d' "$CORE_SOURCE")
  trap - EXIT
}

test_probe_debug_bundle_excludes_rank_credentials() {
  load_core
  local token='R5_UNIQUE_RANK_TOKEN_20261208'
  local speedtest_archive="$R5_CASE_DIR/speedtest-debug-upload.tar.gz"
  local probe_archive="$R5_CASE_DIR/probe-debug-upload.tar.gz"
  local members contents speedtest_members endpoint archive failures=0
  DEBUG_MODE=1
  mkdir -p "$RESULT_DIR/speedtest-debug"
  printf 'META\t1|Shanghai\nRANK\tsession-42|%s|2026-12-08T10:00:00Z|2026-12-08T10:05:00Z|203.0.113.8|1|\nROW\tIPv4;100|2|90|node|city\n' \
    "$token" > "$RESULT_DIR/speedtest.state"
  printf 'debug marker %s\n' "$token" > "$RESULT_DIR/speedtest.log"
  printf 'progress=%s\n' "$token" > "$RESULT_DIR/speedtest.progress"
  printf '{"sessionId":"session-42","token":"%s"}\n' "$token" > "$RESULT_DIR/rank_session_response.json"
  printf 'debug marker %s\n' "$token" > "$RESULT_DIR/speedtest-debug/failure.stderr.txt"
  printf 'reason=curl timeout\n' > "$RESULT_DIR/speedtest-debug/safe.meta.txt"

  curl() {
    local response_file='' data_file='' arg
    while [ "$#" -gt 0 ]; do
      arg="$1"; shift
      case "$arg" in
        -o) response_file="$1"; shift ;;
        -w|-H) shift ;;
        --data-binary) data_file="${1#@}"; shift ;;
        *) endpoint="$arg" ;;
      esac
    done
    [ -f "$data_file" ] || fail 'probe bundle upload did not pass a readable archive'
    case "$endpoint" in
      */speedtest-debug/*) cp "$data_file" "$speedtest_archive" ;;
      */probe-debug/*) cp "$data_file" "$probe_archive" ;;
      *) fail "unexpected debug upload endpoint: $endpoint" ;;
    esac
    printf '{"ok":true}\n' > "$response_file"
    printf '200'
  }

  upload_speedtest_debug_bundle 'report-42'
  upload_probe_debug_bundle 'report-42'
  for archive in "$speedtest_archive" "$probe_archive"; do
    [ -f "$archive" ] || fail "debug archive was not captured by upload stub: $archive"
    members=$(tar -tzf "$archive")
    [ "$archive" != "$speedtest_archive" ] || speedtest_members="$members"
    if printf '%s\n' "$members" | grep -Eq '(^|/)speedtest\.state$'; then
      printf 'FAIL: raw speedtest.state was included in uploaded archive: %s\n' "$archive" >&2
      failures=$((failures + 1))
    fi
    if printf '%s\n' "$members" | grep -Eq '(^|/)rank_session_response\.json$'; then
      printf 'FAIL: rank_session_response.json was included in uploaded archive: %s\n' "$archive" >&2
      failures=$((failures + 1))
    fi
    if printf '%s\n' "$members" | grep -Eq '(^|/)(speedtest\.log|speedtest\.progress|failure\.stderr\.txt)$'; then
      printf 'FAIL: a token-bearing speedtest diagnostic file was included in uploaded archive: %s\n' "$archive" >&2
      failures=$((failures + 1))
    fi
    contents=$(tar -xOzf "$archive")
    if printf '%s' "$contents" | grep -Fq "$token"; then
      printf 'FAIL: rank session token appeared in uploaded archive: %s\n' "$archive" >&2
      failures=$((failures + 1))
    fi
  done
  printf '%s\n' "$speedtest_members" | grep -Fq 'safe.meta.txt' ||
    fail 'non-sensitive speedtest debug metadata was omitted'
  [ "$failures" -eq 0 ] || return 1
}

test_rootfs_cleanup_retains_runtime_dir_after_unmount_failure() {
  local cleanup_source="$R5_CASE_DIR/cleanup-function.sh"
  sed -n '/^cleanup() {/,/^}/p' "$ROOTFS_SOURCE" > "$cleanup_source"
  local runtime="$R5_CASE_DIR/runtime" rootfs_parent="$R5_CASE_DIR/rootfs-parent"
  local output_file="$R5_CASE_DIR/cleanup.log"
  mkdir -p "$runtime/guest-tmp" "$rootfs_parent/rootfs"

  terminate_child() { :; }
  persist_guest_outputs() { :; }
  umount() { return 1; }
  mountpoint() { return 0; }
  sleep() { :; }
  rm() { printf '%s\n' "$*" >> "$R5_CASE_DIR/rm.calls"; }
  source "$cleanup_source"

  CREATED_ROOTFS=1
  KEEP_ROOTFS=1
  INTERRUPTED=1
  UNMOUNT_FAILED=0
  TEMP_ROOT_PARENT="$rootfs_parent"
  RUNTIME_DIR="$runtime"
  CHILD_PID=''
  DOCKER_CID=''
  DOCKER_REMOVE_IMAGE=0
  MOUNTED=("$rootfs_parent/rootfs/tmp")

  cleanup > "$output_file" 2>&1
  if grep -Fq -- "$runtime" "$R5_CASE_DIR/rm.calls" 2>/dev/null; then
    fail 'runtime directory was removed after an unmount failure'
  fi
  grep -Fq "已保留临时目录: $runtime" "$output_file" ||
    fail 'unmount failure did not report the retained runtime directory'
  assert_equal "$UNMOUNT_FAILED" 1

  umount() { return 0; }
  mountpoint() { return 1; }
  cleanup >/dev/null 2>&1
  grep -Fq -- "-rf -- $runtime" "$R5_CASE_DIR/rm.calls" ||
    fail 'runtime directory was not removed after retrying cleanup successfully'
  assert_equal "$UNMOUNT_FAILED" 0
}

test_rootfs_cleanup_removes_runtime_dir_after_success() {
  local cleanup_source="$R5_CASE_DIR/cleanup-function.sh"
  sed -n '/^cleanup() {/,/^}/p' "$ROOTFS_SOURCE" > "$cleanup_source"
  local runtime="$R5_CASE_DIR/runtime" rootfs_parent="$R5_CASE_DIR/rootfs-parent"
  mkdir -p "$runtime/guest-tmp" "$rootfs_parent/rootfs"

  terminate_child() { :; }
  persist_guest_outputs() { :; }
  umount() { return 0; }
  mountpoint() { return 1; }
  sleep() { :; }
  rm() { printf '%s\n' "$*" >> "$R5_CASE_DIR/rm.calls"; }
  source "$cleanup_source"

  CREATED_ROOTFS=1
  KEEP_ROOTFS=1
  INTERRUPTED=0
  UNMOUNT_FAILED=1
  TEMP_ROOT_PARENT="$rootfs_parent"
  RUNTIME_DIR="$runtime"
  CHILD_PID=''
  DOCKER_CID=''
  DOCKER_REMOVE_IMAGE=0
  MOUNTED=("$rootfs_parent/rootfs/tmp")

  cleanup >/dev/null 2>&1
  grep -Fq -- "-rf -- $runtime" "$R5_CASE_DIR/rm.calls" ||
    fail 'runtime directory was not removed after successful unmount'
  assert_equal "$UNMOUNT_FAILED" 0
}

if [ "${1:-}" = --case ]; then
  shift
  "$@"
  exit 0
fi

RUN_ROOT=${R5_TEST_RUN_ROOT:-$REPO_ROOT/artifacts/tmp/round5-test-runs}
mkdir -p "$RUN_ROOT"
RUN_DIR=$(mktemp -d "$RUN_ROOT/run.XXXXXX")
tests=(
  test_probe_debug_bundle_excludes_rank_credentials
  test_rootfs_cleanup_retains_runtime_dir_after_unmount_failure
  test_rootfs_cleanup_removes_runtime_dir_after_success
)
if [ "$#" -gt 0 ]; then tests=("$@"); fi
passed=0
failed=0
for test_name in "${tests[@]}"; do
  export R5_CASE_DIR="$RUN_DIR/$test_name"
  export TMPDIR="$R5_CASE_DIR/tmp"
  mkdir -p "$TMPDIR"
  if timeout 30 env -i \
    PATH="$PATH" HOME="${HOME:-}" TMPDIR="$TMPDIR" R5_CASE_DIR="$R5_CASE_DIR" \
    LANG="${LANG:-}" LC_ALL="${LC_ALL:-}" \
    SYSTEMROOT="${SYSTEMROOT:-}" WINDIR="${WINDIR:-}" \
    bash "$0" --case "$test_name" > "$R5_CASE_DIR/output.log" 2>&1; then
    printf 'PASS %s\n' "$test_name"
    passed=$((passed + 1))
  else
    status=$?
    printf 'FAIL %s (exit %s)\n' "$test_name" "$status"
    cat "$R5_CASE_DIR/output.log"
    failed=$((failed + 1))
  fi
done
printf '\n%s passed; %s failed\nArtifacts: %s\n' "$passed" "$failed" "$RUN_DIR"
[ "$failed" -eq 0 ]
