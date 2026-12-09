#!/usr/bin/env bash
# C10/C11 离线回归：诊断包凭证排除与 rootfs 清理决策。
set -euo pipefail

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
CORE_SOURCE="$REPO_ROOT/runTcpQuality-core.sh"
ROOTFS_SOURCE=${R7_ROOTFS_SOURCE:-$REPO_ROOT/runTcpQuality-rootfs.sh}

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

setup_rootfs_output_case() {
  source <(sed -n '/^persist_guest_outputs() {/,/^}/p; /^cleanup() {/,/^}/p' "$ROOTFS_SOURCE")
  RUNTIME_DIR="$R5_CASE_DIR/runtime"
  GUEST_TMP_HOST="$RUNTIME_DIR/guest-tmp"
  OUTPUT_DIR="$R5_CASE_DIR/output"
  OUTPUTS_PERSISTED=0
  OUTPUTS_PERSIST_FAILED=0
  INTERRUPTED=0
  CREATED_ROOTFS=0
  DOCKER_CID=''
  DOCKER_REMOVE_IMAGE=0
  MOUNTED=()
  terminate_child() { :; }
  mkdir -p "$GUEST_TMP_HOST"
  printf 'original CSV\n' > "$GUEST_TMP_HOST/report.csv"
  printf 'original log\n' > "$GUEST_TMP_HOST/probe.log"
}

test_rootfs_output_move_failure_retains_and_retries() {
  setup_rootfs_output_case
  mv() { return 17; }
  cleanup > "$R5_CASE_DIR/cleanup.log" 2>&1
  assert_equal "$OUTPUTS_PERSISTED" 0
  assert_equal "$OUTPUTS_PERSIST_FAILED" 1
  assert_equal "$(cat "$GUEST_TMP_HOST/report.csv")" 'original CSV'
  assert_equal "$(cat "$GUEST_TMP_HOST/probe.log")" 'original log'
  grep -Fq "已保留临时目录: $RUNTIME_DIR" "$R5_CASE_DIR/cleanup.log" || fail 'missing retained output path'
  unset -f mv
  cleanup
  assert_equal "$OUTPUTS_PERSISTED" 1
  assert_equal "$OUTPUTS_PERSIST_FAILED" 0
  [ ! -d "$RUNTIME_DIR" ] || fail 'successful persistence retry retained runtime'
  assert_equal "$(cat "$OUTPUT_DIR/report.csv")" 'original CSV'
  assert_equal "$(cat "$OUTPUT_DIR/probe.log")" 'original log'
}

test_rootfs_output_mkdir_failure_retains() {
  setup_rootfs_output_case
  mkdir() { return 17; }
  cleanup > "$R5_CASE_DIR/cleanup.log" 2>&1
  assert_equal "$OUTPUTS_PERSISTED" 0
  assert_equal "$OUTPUTS_PERSIST_FAILED" 1
  [ -f "$GUEST_TMP_HOST/report.csv" ] || fail 'mkdir failure lost original output'
  grep -Fq "已保留临时目录: $RUNTIME_DIR" "$R5_CASE_DIR/cleanup.log" || fail 'missing retained output path'
}

test_rootfs_partial_output_move_retries_without_overwrite() {
  setup_rootfs_output_case
  mkdir -p "$OUTPUT_DIR"
  printf 'existing CSV\n' > "$OUTPUT_DIR/report.csv"
  mv() { [[ "$*" != *probe.log* ]] && command mv "$@"; }
  cleanup > "$R5_CASE_DIR/cleanup.log" 2>&1
  assert_equal "$OUTPUTS_PERSISTED" 0
  assert_equal "$(cat "$OUTPUT_DIR/report.csv")" 'existing CSV'
  assert_equal "$(cat "$OUTPUT_DIR/report.1.csv")" 'original CSV'
  [ -f "$GUEST_TMP_HOST/probe.log" ] || fail 'partial move lost pending log'
  unset -f mv
  cleanup
  assert_equal "$OUTPUTS_PERSISTED" 1
  assert_equal "$(cat "$OUTPUT_DIR/probe.log")" 'original log'
  [ ! -d "$RUNTIME_DIR" ] || fail 'partial move retry retained runtime'
}

test_rootfs_interrupted_cleanup_persists_outputs() {
  setup_rootfs_output_case
  INTERRUPTED=1
  cleanup > "$R5_CASE_DIR/cleanup.log" 2>&1
  assert_equal "$OUTPUTS_PERSISTED" 1
  assert_equal "$(cat "$OUTPUT_DIR/report.csv")" 'original CSV'
  assert_equal "$(cat "$OUTPUT_DIR/probe.log")" 'original log'
  [ ! -d "$RUNTIME_DIR" ] || fail 'interrupted cleanup retained already saved outputs'
}

test_rootfs_interrupted_move_failure_retains_and_retries() {
  setup_rootfs_output_case
  INTERRUPTED=1
  mv() { return 17; }
  cleanup > "$R5_CASE_DIR/cleanup.log" 2>&1
  assert_equal "$OUTPUTS_PERSISTED" 0
  assert_equal "$OUTPUTS_PERSIST_FAILED" 1
  assert_equal "$(cat "$GUEST_TMP_HOST/report.csv")" 'original CSV'
  assert_equal "$(cat "$GUEST_TMP_HOST/probe.log")" 'original log'
  grep -Fq "$RUNTIME_DIR" "$R5_CASE_DIR/cleanup.log" || fail 'missing interrupted output recovery path'
  unset -f mv
  cleanup
  assert_equal "$OUTPUTS_PERSISTED" 1
  assert_equal "$(cat "$OUTPUT_DIR/report.csv")" 'original CSV'
  [ ! -d "$RUNTIME_DIR" ] || fail 'interrupted persistence retry retained runtime'
}

prepare_rootfs_guest_wrapper() {
  # 运行实际 trap、cleanup 和 guest 启动段，替代准备 rootfs/挂载的特权步骤。
  local wrapper="$R5_CASE_DIR/wrapper.sh"
  {
    printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail'
    sed -n '/^CREATED_ROOTFS=0/,/^verify_sha256() {/p' "$ROOTFS_SOURCE" | sed '$d'
    cat <<'EOF'
OUTPUT_DIR="$R5_CASE_DIR/output"
RUNTIME_DIR="$R5_CASE_DIR/runtime"
GUEST_TMP_HOST="$RUNTIME_DIR/guest-tmp"
mkdir -p "$GUEST_TMP_HOST"
printf 'guest result\n' > "$GUEST_TMP_HOST/report.csv"
if [ "${R7_MOVE_FAIL:-0}" = 1 ]; then mv() { return 17; }; fi
guest_command=(bash "$R5_CASE_DIR/guest.sh" "${R7_GUEST_RC:-0}")
EOF
    sed -n '/^set +e$/,$p' "$ROOTFS_SOURCE"
  } > "$wrapper"
}

test_rootfs_guest_term_stops_promptly() {
  prepare_rootfs_guest_wrapper
  cat > "$R5_CASE_DIR/guest.sh" <<'EOF'
#!/usr/bin/env bash
sleep 8 &
sleeper=$!
trap 'printf "TERM\n" > "$R5_CASE_DIR/guest.signal"; kill "$sleeper" 2>/dev/null; wait "$sleeper" 2>/dev/null; exit 143' TERM
printf '%s\n' "$BASHPID" > "$R5_CASE_DIR/guest.pid"
wait "$sleeper"
EOF
  bash "$R5_CASE_DIR/wrapper.sh" > "$R5_CASE_DIR/wrapper.log" 2>&1 &
  local wrapper_pid=$! attempt status=0 timely=0 started elapsed
  for attempt in {1..100}; do
    [ ! -s "$R5_CASE_DIR/guest.pid" ] || break
    sleep 0.02
  done
  [ -s "$R5_CASE_DIR/guest.pid" ] || fail 'guest did not start'
  started=$(date +%s%3N)
  kill -TERM "$wrapper_pid"
  for attempt in {1..100}; do
    if ! kill -0 "$wrapper_pid" 2>/dev/null; then timely=1; break; fi
    sleep 0.02
  done
  if [ "$timely" -ne 1 ]; then
    kill -TERM "$(cat "$R5_CASE_DIR/guest.pid")" 2>/dev/null || true
  fi
  wait "$wrapper_pid" || status=$?
  elapsed=$(( $(date +%s%3N) - started ))
  printf 'TERM exit latency: %s ms; guest sleep: 8000 ms\n' "$elapsed"
  assert_equal "$timely" 1
  [ "$elapsed" -lt 3000 ] || fail "wrapper took too long to stop: ${elapsed}ms"
  assert_equal "$status" 143
  assert_equal "$(cat "$R5_CASE_DIR/guest.signal")" TERM
  assert_equal "$(cat "$R5_CASE_DIR/output/report.csv")" 'guest result'
}

test_rootfs_guest_exit_code_survives_persist_failure() {
  prepare_rootfs_guest_wrapper
  printf '#!/usr/bin/env bash\nexit "$1"\n' > "$R5_CASE_DIR/guest.sh"
  local code status mode
  for mode in 0 1; do
    for code in 0 17 127; do
      status=0
      R7_GUEST_RC="$code" R7_MOVE_FAIL="$mode" bash "$R5_CASE_DIR/wrapper.sh" > "$R5_CASE_DIR/wrapper.log" 2>&1 || status=$?
      assert_equal "$status" "$code"
      if [ "$mode" -eq 1 ]; then
        [ -f "$R5_CASE_DIR/runtime/guest-tmp/report.csv" ] || fail 'guest exit lost unsaved output'
      else
        [ ! -d "$R5_CASE_DIR/runtime" ] || fail 'normal guest exit retained runtime'
      fi
    done
  done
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
  test_rootfs_output_move_failure_retains_and_retries
  test_rootfs_output_mkdir_failure_retains
  test_rootfs_partial_output_move_retries_without_overwrite
  test_rootfs_interrupted_cleanup_persists_outputs
  test_rootfs_interrupted_move_failure_retains_and_retries
  test_rootfs_guest_term_stops_promptly
  test_rootfs_guest_exit_code_survives_persist_failure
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
    R7_ROOTFS_SOURCE="$ROOTFS_SOURCE" \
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
