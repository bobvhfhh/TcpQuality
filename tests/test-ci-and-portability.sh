#!/usr/bin/env bash
# C12–C16 离线回归：执行真实 workflow 命令块、旧 Bash 等待分支和辅助采样回退。
set -euo pipefail

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
CORE_SOURCE=${R6_CORE_SOURCE:-$REPO_ROOT/runTcpQuality-core.sh}
ROOTFS_SOURCE=${R6_ROOTFS_SOURCE:-$REPO_ROOT/runTcpQuality-rootfs.sh}
CI_SOURCE="$REPO_ROOT/.github/workflows/rootfs-ci.yml"
RELEASE_SOURCE="$REPO_ROOT/.github/workflows/rootfs-release.yml"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_equal() { [ "$1" = "$2" ] || fail "expected <$2>, got <$1>"; }

# 提取本仓库 YAML step 的 run 内容；不替代完整 YAML 解析器。
extract_run() {
  awk -v step="$2" '
    { line = $0; sub(/^[ ]+/, "", line) }
    line == "- name: " step { selected = 1; next }
    selected && !block && line ~ /^run: / {
      if (line == "run: |") {
        block = 1; body_indent = index($0, "run:") + 1; next
      }
      sub(/^run: /, "", line); print line; found = 1; exit
    }
    block {
      if ($0 ~ /^[ ]*$/) { print ""; next }
      if (match($0, /[^ ]/) <= body_indent) exit
      print substr($0, body_indent + 1); found = 1
    }
    END { if (!found) exit 1 }
  ' "$1"
}

load_core() {
  source <(sed '/^bootstrap_nixos_environment /d; /^parse_args /,$d; s/BASH_VERSINFO\[0\]/R6_BASH_MAJOR/g; s/BASH_VERSINFO\[1\]/R6_BASH_MINOR/g' "$CORE_SOURCE")
  trap - EXIT
  show_progress() { :; }
}

assert_ci_rejects_invalid_script() {
  local fixture="$R6_CASE_DIR/repo" script
  mkdir -p "$fixture/tests"
  cp "$REPO_ROOT/tests/check.sh" "$fixture/tests/check.sh"
  for script in runTcpQuality.sh runTcpQuality-beta.sh runTcpQuality-core.sh runTcpQuality-rootfs.sh tests/test-fixture.sh; do
    printf '#!/usr/bin/env bash\ntrue\n' > "$fixture/$script"
  done
  printf 'if then\n' > "$fixture/$1"
  extract_run "$CI_SOURCE" 'Validate Bash syntax' > "$R6_CASE_DIR/ci-syntax.sh"
  if (cd "$fixture"; bash "$R6_CASE_DIR/ci-syntax.sh"); then
    fail "CI accepted a syntax error in $1"
  fi
}
test_ci_checks_rootfs_syntax() { assert_ci_rejects_invalid_script runTcpQuality-rootfs.sh; }
test_ci_checks_beta_syntax() { assert_ci_rejects_invalid_script runTcpQuality-beta.sh; }
test_ci_checks_test_syntax() { assert_ci_rejects_invalid_script tests/test-fixture.sh; }

test_ci_runs_regressions() {
  local fixture="$R6_CASE_DIR/repo" script
  mkdir -p "$fixture/tests"
  for script in "$REPO_ROOT"/tests/test-*.sh; do
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s" >> "$R6_CASE_DIR/executed"\n' \
      "${script##*/}" > "$fixture/tests/${script##*/}"
  done
  extract_run "$CI_SOURCE" 'Run offline regression tests' > "$R6_CASE_DIR/ci-regressions.sh" ||
    fail 'CI has no offline regression step'
  (cd "$fixture"; bash "$R6_CASE_DIR/ci-regressions.sh")
  for script in "$REPO_ROOT"/tests/test-*.sh; do
    grep -Fxq "${script##*/}" "$R6_CASE_DIR/executed" || fail "CI skipped ${script##*/}"
  done
  printf 'exit 19\n' > "$fixture/tests/test-entry-and-args.sh"
  if (cd "$fixture"; bash "$R6_CASE_DIR/ci-regressions.sh"); then
    fail 'CI swallowed a failing regression suite'
  fi
}

test_workflow_run_blocks_have_valid_bash_syntax() {
  local file step index=0
  while IFS='|' read -r file step; do
    index=$((index + 1))
    extract_run "$REPO_ROOT/$file" "$step" > "$R6_CASE_DIR/block-$index.sh"
    bash -n "$R6_CASE_DIR/block-$index.sh"
  done <<'EOF'
.github/workflows/rootfs-ci.yml|Validate Bash syntax
.github/workflows/rootfs-ci.yml|Run offline regression tests
.github/workflows/rootfs-release.yml|Validate Bash syntax
.github/workflows/rootfs-release.yml|Run offline regression tests
.github/workflows/rootfs-release.yml|Select immutable release tag and channel alias
.github/workflows/rootfs-release.yml|Generate manifest
.github/workflows/rootfs-release.yml|Publish immutable release
.github/workflows/rootfs-release.yml|Update channel alias
.github/actions/build-rootfs/action.yml|Build rootfs
.github/actions/build-rootfs/action.yml|Validate rootfs
EOF
}

prepare_release_assets() {
  local arch format file
  mkdir "$R6_CASE_DIR/dist"
  for arch in amd64 arm64; do
    for format in gz xz; do
      file="tcpquality-rootfs-$arch.tar.$format"
      printf 'fixture-%s\n' "$file" > "$R6_CASE_DIR/dist/$file"
      (cd "$R6_CASE_DIR/dist"; sha256sum "$file" > "$file.sha256")
    done
  done
  extract_run "$RELEASE_SOURCE" 'Generate manifest' > "$R6_CASE_DIR/manifest.sh"
  export RELEASE_TAG=v1.00043
  # manifest 的 jq 只负责序列化；本用例验证其前面的真实文件校验。
  jq() { printf '{}\n'; }
  export -f jq
}
test_release_rejects_corrupt_artifact() {
  prepare_release_assets
  printf 'corrupt\n' >> "$R6_CASE_DIR/dist/tcpquality-rootfs-arm64.tar.xz"
  if (cd "$R6_CASE_DIR"; bash manifest.sh); then
    fail 'release accepted an artifact that disagrees with its build checksum'
  fi
}
test_release_accepts_matching_checksums() {
  prepare_release_assets
  (cd "$R6_CASE_DIR"; bash manifest.sh)
  [ -s "$R6_CASE_DIR/dist/rootfs-manifest.json" ] || fail 'manifest was not generated'
}

test_release_rejects_existing_git_tag() {
  extract_run "$RELEASE_SOURCE" 'Publish immutable release' > "$R6_CASE_DIR/publish.sh"
  export RELEASE_TAG=v1.00043 GITHUB_SHA=0123456789012345678901234567890123456789
  git() {
    [ "$*" = "ls-remote --exit-code --tags origin refs/tags/v1.00043" ] || return 99
    printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\trefs/tags/v1.00043\n'
  }
  gh() {
    case "$1 $2" in
      'release view') return 1 ;;
      'release create') printf 'created\n' > "$R6_CASE_DIR/published" ;;
      *) return 98 ;;
    esac
  }
  export -f git gh
  if bash "$R6_CASE_DIR/publish.sh"; then fail 'existing Git tag was accepted as a new immutable release'; fi
  [ ! -e "$R6_CASE_DIR/published" ] || fail 'release was published against an existing tag'
}

test_release_stops_when_tag_lookup_fails() {
  extract_run "$RELEASE_SOURCE" 'Publish immutable release' > "$R6_CASE_DIR/publish.sh"
  export RELEASE_TAG=v1.00043
  git() { return 128; }
  gh() { printf 'unexpected publication\n' > "$R6_CASE_DIR/published"; }
  export -f git gh
  local status=0
  bash "$R6_CASE_DIR/publish.sh" || status=$?
  assert_equal "$status" 128
  [ ! -e "$R6_CASE_DIR/published" ] || fail 'tag lookup error did not stop publication'
}

test_release_publishes_new_tag_with_expected_assets() {
  extract_run "$RELEASE_SOURCE" 'Publish immutable release' > "$R6_CASE_DIR/publish.sh"
  export RELEASE_TAG=v1.00043 GITHUB_SHA=0123456789012345678901234567890123456789
  git() { return 2; }
  gh() {
    case "$1 $2" in
      'release view') return 1 ;;
      'release create') printf '%s\n' "$@" > "$R6_CASE_DIR/published.args" ;;
      *) return 98 ;;
    esac
  }
  export -f git gh
  bash "$R6_CASE_DIR/publish.sh"
  local file
  assert_equal "$(head -n 3 "$R6_CASE_DIR/published.args")" $'release\ncreate\nv1.00043'
  assert_equal "$(awk 'take {print; exit} $0 == "--target" {take=1}' "$R6_CASE_DIR/published.args")" "$GITHUB_SHA"
  for file in rootfs-manifest.json tcpquality-rootfs-amd64.tar.gz tcpquality-rootfs-amd64.tar.xz \
    tcpquality-rootfs-arm64.tar.gz tcpquality-rootfs-arm64.tar.xz; do
    grep -Fxq "dist/$file" "$R6_CASE_DIR/published.args" || fail "release omitted $file"
  done
}

test_release_selects_tags_and_validates_input() {
  extract_run "$RELEASE_SOURCE" 'Select immutable release tag and channel alias' > "$R6_CASE_DIR/select.sh"
  gh() {
    [ "$1 $2 $3" = 'release list --repo' ] || return 98
    printf 'v1.00009\nv1.00042\nv1.latest\nv1beta.latest\nunrelated-tag\n'
  }
  export -f gh
  export GH_REPO=fixture/repo GITHUB_OUTPUT="$R6_CASE_DIR/tag.output" INPUT_RELEASE_TAG=''
  export GITHUB_REF_NAME=main
  bash "$R6_CASE_DIR/select.sh"
  assert_equal "$(cat "$GITHUB_OUTPUT")" $'release_tag=v1.00043\nalias_tag=v1.latest'
  : > "$GITHUB_OUTPUT"
  export GITHUB_REF_NAME=v1beta INPUT_RELEASE_TAG=v1.00050
  bash "$R6_CASE_DIR/select.sh"
  assert_equal "$(cat "$GITHUB_OUTPUT")" $'release_tag=v1.00050\nalias_tag=v1beta.latest'
  export INPUT_RELEASE_TAG='v1.latest; exit 0'
  if bash "$R6_CASE_DIR/select.sh"; then fail 'invalid manual release tag was accepted'; fi
  export INPUT_RELEASE_TAG='' GITHUB_REF_NAME=feature
  if bash "$R6_CASE_DIR/select.sh"; then fail 'release was allowed from an unsupported branch'; fi
}

assert_old_bash_workers() {
  R6_BASH_MAJOR=${1%.*}; R6_BASH_MINOR=${1#*.}
  load_core
  local first_pid second_pid expected=$2
  WORKER_PIDS=()
  (sleep 0.05; exit "$3") &
  first_pid=$!; WORKER_PIDS+=("$first_pid")
  wait_for_worker_slot 3 0
  (sleep 0.1; exit 0) &
  second_pid=$!; WORKER_PIDS+=("$second_pid")
  wait_for_worker_slot 3 0
  sleep 0.2
  wait_for_workers 0
  assert_equal "$RESULTS_INCOMPLETE" "$expected"
  assert_equal "$(jobs -pr)" ''
  if [ "$expected" -eq 1 ]; then
    wait_for_workers 0
    assert_equal "$RESULTS_INCOMPLETE" 1
  fi
}
test_bash50_completed_failure() { assert_old_bash_workers 5.0 1 17; }
test_bash43_completed_127() { assert_old_bash_workers 4.3 1 127; }
test_bash42_completed_failure() { assert_old_bash_workers 4.2 1 17; }
test_bash50_success() { assert_old_bash_workers 5.0 0 0; }
test_bash42_success() { assert_old_bash_workers 4.2 0 0; }
test_bash50_failed_slot_wakes() {
  R6_BASH_MAJOR=5; R6_BASH_MINOR=0
  load_core
  WORKER_PIDS=()
  (while [ ! -e "$R6_CASE_DIR/release" ]; do sleep 0.02; done) &
  local slow_pid=$!
  WORKER_PIDS+=("$slow_pid")
  (sleep 0.05; exit 127) &
  WORKER_PIDS+=("$!")
  wait_for_worker_slot 2 0
  kill -0 "$slow_pid" || fail 'slot did not wake while another worker was running'
  : > "$R6_CASE_DIR/release"
  wait_for_workers 0
  assert_equal "$RESULTS_INCOMPLETE" 1
}

assert_old_bash_main_reports_worker_failure() {
  R6_BASH_MAJOR=${1%.*}; R6_BASH_MINOR=${1#*.}
  load_core
  init_privilege() { :; }; require_raw_socket_privilege() { :; }
  clear() { :; }; print_header() { :; }
  check_curl() { :; }; check_nping() { :; }; check_traceroute() { :; }
  check_nexttrace() { return 1; }
  detect_ip_stack() { IPV4_WORK=1; IPV6_WORK=0; }
  start_route_background() { :; }; wait_route_background() { :; }
  require_remote_nodes() {
    REMOTE_CDN4_NODES=('北京|电信|fixture.example|8.8.8.8|443' '上海|联通|fixture.example|1.1.1.1|443')
  }
  test_one() {
    printf 'OK|%s|%s|fixture.example|8.8.8.8|1|1|0.00|10.000\n' "$3" "$4" > "$RESULT_DIR/cdn4_$6"
    [ "$6" -ne 1 ] || return 17
  }
  # 让 worker 在主流程进入最终 wait 前完成，验证启动处实际登记了 PID。
  show_progress() { sleep 0.15; }
  check_worker_results() {
    assert_equal "$1/$2" 2/2
    assert_equal "$RESULTS_INCOMPLETE" 1
    exit 0
  }
  parse_args -v4
  main
  fail 'main did not reach the worker result check'
}
test_bash50_main_tracks_completed_worker() { assert_old_bash_main_reports_worker_failure 5.0; }
test_bash42_main_tracks_completed_worker() { assert_old_bash_main_reports_worker_failure 4.2; }

test_rootfs_forwards_international_tuning() {
  local source="$ROOTFS_SOURCE"
  mkdir "$R6_CASE_DIR/bin"
  cat > "$R6_CASE_DIR/bin/chroot" <<'EOF'
#!/usr/bin/env bash
printf 'max=%s;seconds=%s;rate=%s;connect=%s;budget=%s\n' \
  "${TCPQUALITY_INTERNATIONAL_MAX_IPS:-}" "${TCPQUALITY_INTERNATIONAL_IPERF_SECONDS:-}" \
  "${TCPQUALITY_INTERNATIONAL_IPERF_RATE:-}" "${TCPQUALITY_INTERNATIONAL_IPERF_CONNECT_TIMEOUT_MS:-}" \
  "${TCPQUALITY_INTERNATIONAL_IPERF_BUDGET_SECONDS:-}"
EOF
  chmod +x "$R6_CASE_DIR/bin/chroot"
  awk '/^guest_term=/{selected=1} /^set \+e/{if(selected) exit} selected' "$source" > "$R6_CASE_DIR/guest-env.sh"
  export TCPQUALITY_INTERNATIONAL_MAX_IPS=1 TCPQUALITY_INTERNATIONAL_IPERF_SECONDS=7
  export TCPQUALITY_INTERNATIONAL_IPERF_RATE=2M TCPQUALITY_INTERNATIONAL_IPERF_CONNECT_TIMEOUT_MS=8000
  export TCPQUALITY_INTERNATIONAL_IPERF_BUDGET_SECONDS=60
  local GUEST_PATH="$R6_CASE_DIR/bin:$PATH" ROOTFS_DIR="$R6_CASE_DIR/guest"
  source "$R6_CASE_DIR/guest-env.sh"
  assert_equal "$("${guest_command[@]}")" 'max=1;seconds=7;rate=2M;connect=8000;budget=60'
}

test_nix_sudo_forwards_international_tuning() {
  R6_BASH_MAJOR=5; R6_BASH_MINOR=2
  load_core
  mkdir "$R6_CASE_DIR/bin"
  cat > "$R6_CASE_DIR/bin/nix" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 0 ] && [ "$1" != --command ]; do shift; done
shift
exec "$@"
EOF
  cat > "$R6_CASE_DIR/bin/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$R6_CASE_DIR/sudo-env.args"
EOF
  chmod +x "$R6_CASE_DIR/bin/"*
  PATH="$R6_CASE_DIR/bin:$PATH"
  is_nixos() { return 0; }
  id() { printf '1000\n'; }
  mktemp() { command mktemp "$TMPDIR/tcpquality-nixos.XXXXXX.sh"; }
  export TCPQUALITY_INTERNATIONAL_MAX_IPS=1 TCPQUALITY_INTERNATIONAL_IPERF_SECONDS=7
  export TCPQUALITY_INTERNATIONAL_IPERF_RATE=2M TCPQUALITY_INTERNATIONAL_IPERF_CONNECT_TIMEOUT_MS=8000
  export TCPQUALITY_INTERNATIONAL_IPERF_BUDGET_SECONDS=60
  (bootstrap_nixos_environment -v4)
  local setting
  for setting in TCPQUALITY_INTERNATIONAL_MAX_IPS=1 TCPQUALITY_INTERNATIONAL_IPERF_SECONDS=7 \
    TCPQUALITY_INTERNATIONAL_IPERF_RATE=2M TCPQUALITY_INTERNATIONAL_IPERF_CONNECT_TIMEOUT_MS=8000 \
    TCPQUALITY_INTERNATIONAL_IPERF_BUDGET_SECONDS=60; do
    grep -Fxq "$setting" "$R6_CASE_DIR/sudo-env.args" || fail "Nix sudo omitted $setting"
  done
}

test_rootfs_defaults_to_main_release_channel() {
  unset TCPQUALITY_ROOTFS_RELEASE_TAG TCPQUALITY_RAW_BASE
  source <(sed '/^usage() {/,${d;}' "$ROOTFS_SOURCE")
  assert_equal "$ROOTFS_RELEASE_TAG" v1.latest
  assert_equal "$TCPQUALITY_RAW_BASE" https://raw.githubusercontent.com/bobvhfhh/TcpQuality/main
}
test_rootfs_preserves_explicit_release_channel() {
  export TCPQUALITY_ROOTFS_RELEASE_TAG=v1.00050
  source <(sed '/^usage() {/,${d;}' "$ROOTFS_SOURCE")
  assert_equal "$ROOTFS_RELEASE_TAG" v1.00050
}
test_rootfs_asset_fallback_uses_fork_source() {
  source <(sed -n '/^resolve_tcpquality_asset() {/,/^}/p' "$ROOTFS_SOURCE")
  SCRIPT_DIR="$R6_CASE_DIR/no-local-assets"
  TCPQUALITY_RAW_BASE=https://unavailable.example/main
  unset TCPQUALITY_ASSET_BASE TCPQUALITY_TCP_INFO_SOURCE
  curl() {
    local url output
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -o) output="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        *) shift ;;
      esac
    done
    printf '%s\n' "$url" >> "$R6_CASE_DIR/asset.urls"
    [ "$url" = https://raw.githubusercontent.com/bobvhfhh/TcpQuality/main/tcpquality-tcpinfo.c ] || return 22
    cp "$REPO_ROOT/tcpquality-tcpinfo.c" "$output"
  }
  local asset
  asset=$(resolve_tcpquality_asset TCPQUALITY_TCP_INFO_SOURCE tcpquality-tcpinfo.c "$R6_CASE_DIR/tcpinfo.c")
  cmp "$REPO_ROOT/tcpquality-tcpinfo.c" "$asset" || fail 'asset download did not preserve fork source'
  assert_equal "$(cat "$R6_CASE_DIR/asset.urls")" $'https://unavailable.example/main/tcpquality-tcpinfo.c\nhttps://raw.githubusercontent.com/bobvhfhh/TcpQuality/main/tcpquality-tcpinfo.c'
}
test_beta_selects_beta_release_channel() {
  unset TCPQUALITY_ROOTFS_RELEASE_TAG TCPQUALITY_RAW_BASE
  source <(sed '/^case /,$d' "$REPO_ROOT/runTcpQuality-beta.sh")
  assert_equal "$TCPQUALITY_ROOTFS_RELEASE_TAG" v1beta.latest
}

test_trace_counts_unique_ranges() {
  R6_BASH_MAJOR=5; R6_BASH_MINOR=2
  load_core
  SPEEDTEST_RETRANS_TRACE_KEY=seq
  local trace="$R6_CASE_DIR/trace"
  cat > "$trace" <<'EOF'
2|8|8|8|8|0|0|0|0|0|0|0|0|0|0|0|0|0x1|10|20
2|8|8|8|8|0|0|0|0|0|0|0|0|0|0|0|0|0x1|10|20
2|8|8|8|8|0|0|0|0|0|0|0|0|0|0|0|0|0x2|10|20
2|8|8|8|8|0|0|0|0|0|0|0|0|0|0|0|0|0x1|20|30
2|1|1|1|1|0|0|0|0|0|0|0|0|0|0|0|0|0x1|30|40
2|8|8|8|8|0|0|0|0|0|0|0|0|0|0|0|0|0x1|0|0
EOF
  assert_equal "$(speedtest_retrans_trace_count_ipv4 "$trace" 8.8.8.8)" 3
  SPEEDTEST_RETRANS_TRACE_KEY=skb
  printf '%s\n' \
    '2|8|8|8|8|0|0|0|0|0|0|0|0|0|0|0|0|0x1|0x2' \
    '2|8|8|8|8|0|0|0|0|0|0|0|0|0|0|0|0|0x1|0x2' \
    '2|8|8|8|8|0|0|0|0|0|0|0|0|0|0|0|0|0x2|0x2' > "$trace"
  assert_equal "$(speedtest_retrans_trace_count_ipv4 "$trace" 8.8.8.8)" 2
}
test_trace_failure_falls_back() {
  R6_BASH_MAJOR=5; R6_BASH_MINOR=2
  load_core
  local output="$R6_CASE_DIR/probe"
  SPEEDTEST_RETRANS_TRACE_SCRIPT="$REPO_ROOT/tcpquality-retrans-seq.bt"
  SPEEDTEST_RETRANS_TRACE_FALLBACK_SCRIPT="$REPO_ROOT/tcpquality-retrans-skb.bt"
  detect_memory_mb() { printf '1024 512\n'; }
  bpftrace() { printf 'attach failed\n' >&2; return 1; }
  if speedtest_retrans_trace_start "$output"; then fail 'failed bpftrace attach was accepted'; fi
  assert_equal "$SPEEDTEST_RETRANS_TRACE_READY/$SPEEDTEST_RETRANS_TRACE_DISABLED" 0/1
  SPEEDTEST_TCP_INFO_PRELOAD="$R6_CASE_DIR/missing.so"
  ss() { :; }
  speedtest_tcp_info_monitor_loop() { sleep 0.2; }
  speedtest_tcp_info_monitor_start 8.8.8.8 "$output.tcpinfo" -4
  assert_equal "$SPEEDTEST_TCP_INFO_ACTIVE_MODE" ss
  speedtest_tcp_info_monitor_stop
}

if [ "${1:-}" = --case ]; then
  shift
  "$@"
  exit 0
fi

RUN_ROOT=${R6_TEST_RUN_ROOT:-$REPO_ROOT/artifacts/tmp/test-runs}
mkdir -p "$RUN_ROOT"
RUN_DIR=$(mktemp -d "$RUN_ROOT/ci-and-portability.XXXXXX")
tests=(
  test_ci_checks_rootfs_syntax test_ci_checks_beta_syntax test_ci_checks_test_syntax
  test_ci_runs_regressions test_workflow_run_blocks_have_valid_bash_syntax
  test_release_rejects_corrupt_artifact test_release_accepts_matching_checksums
  test_release_rejects_existing_git_tag test_release_stops_when_tag_lookup_fails
  test_release_publishes_new_tag_with_expected_assets
  test_release_selects_tags_and_validates_input
  test_bash50_completed_failure test_bash43_completed_127 test_bash42_completed_failure
  test_bash50_success test_bash42_success test_bash50_failed_slot_wakes
  test_bash50_main_tracks_completed_worker test_bash42_main_tracks_completed_worker
  test_rootfs_forwards_international_tuning test_nix_sudo_forwards_international_tuning
  test_rootfs_defaults_to_main_release_channel
  test_rootfs_asset_fallback_uses_fork_source
  test_rootfs_preserves_explicit_release_channel test_beta_selects_beta_release_channel
  test_trace_counts_unique_ranges test_trace_failure_falls_back
)
if [ "$#" -gt 0 ]; then tests=("$@"); fi
passed=0; failed=0
for test_name in "${tests[@]}"; do
  case_dir="$RUN_DIR/$test_name"
  mkdir -p "$case_dir/tmp"
  if timeout 30 env -i \
    PATH="$PATH" HOME="${HOME:-}" TMPDIR="$case_dir/tmp" R6_CASE_DIR="$case_dir" R6_CORE_SOURCE="$CORE_SOURCE" R6_ROOTFS_SOURCE="$ROOTFS_SOURCE" \
    LANG=C.UTF-8 LC_ALL=C.UTF-8 SYSTEMROOT="${SYSTEMROOT:-}" WINDIR="${WINDIR:-}" \
    bash "$0" --case "$test_name" > "$case_dir/output.log" 2>&1; then
    printf 'PASS %s\n' "$test_name"
    passed=$((passed + 1))
  else
    status=$?
    printf 'FAIL %s (exit %s)\n' "$test_name" "$status"
    cat "$case_dir/output.log"
    failed=$((failed + 1))
  fi
done
printf '\n%s passed; %s failed\nArtifacts: %s\n' "$passed" "$failed" "$RUN_DIR"
[ "$failed" -eq 0 ]
