#!/usr/bin/env bash
# 无 root、网络或 rootfs 的入口、参数和依赖回归检查。
set -euo pipefail

REPO_ROOT=${R1_REPO_ROOT:-$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}
CORE_SOURCE=${R1_CORE_SOURCE:-$REPO_ROOT/runTcpQuality-core.sh}
ENTRY_SOURCE=${R1_ENTRY_SOURCE:-$REPO_ROOT/runTcpQuality.sh}

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_equal() { [ "$1" = "$2" ] || fail "expected <$2>, got <$1>"; }

load_core() {
  # 加载真实定义与初始化，跳过 Nix 引导和末尾的主流程调用。
  source <(sed '/^bootstrap_nixos_environment /d; /^parse_args /,$d' "$CORE_SOURCE")
}

prepare_entry() {
  mkdir -p "$R1_CASE_DIR/entry" "$R1_CASE_DIR/download"
  cp "$ENTRY_SOURCE" "$R1_CASE_DIR/entry/runTcpQuality.sh"
  cat > "$R1_CASE_DIR/download/core.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$R1_CASE_DIR/core.args"
printf '%s\n' "${TCPQUALITY_RAW_BASE:-}" > "$R1_CASE_DIR/raw-base"
exit "${R1_CORE_EXIT:-0}"
EOF
  cat > "$R1_CASE_DIR/download/rootfs.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$R1_CASE_DIR/rootfs.args"
printf '%s\n' "${TCPQUALITY_CORE_SCRIPT:-}" > "$R1_CASE_DIR/core-path"
exit "${R1_CORE_EXIT:-0}"
EOF
}

install_local_scripts() {
  cp "$R1_CASE_DIR/download/core.sh" "$R1_CASE_DIR/entry/runTcpQuality-core.sh"
  cp "$R1_CASE_DIR/download/rootfs.sh" "$R1_CASE_DIR/entry/runTcpQuality-rootfs.sh"
}

assert_no_entry_temps() {
  local path
  for path in "$TMPDIR"/tcpquality-entry.*; do
    [ ! -e "$path" ] || fail "entry temporary directory retained: $path"
  done
}

assert_args_rejected() {
  local status
  if bash "$REPO_ROOT/runTcpQuality-core.sh" "$@" --help > "$R1_CASE_DIR/parse.out" 2>&1; then
    fail "invalid arguments accepted: $*"
  else
    status=$?
  fi
  assert_equal "$status" 1
  if grep -Eq 'integer expression expected|value too great for base' "$R1_CASE_DIR/parse.out"; then
    cat "$R1_CASE_DIR/parse.out" >&2
    fail 'numeric input reached shell arithmetic before validation'
  fi
}

test_count_overflow() { assert_args_rejected --count 18446744073709551616; }
test_size_overflow() { assert_args_rejected --size 18446744073709551616; }
test_parallel_overflow() { assert_args_rejected --parallel 18446744073709551616; }
test_decimal_arguments() {
  load_core
  parse_args --count 0008 --size 0080 --parallel 0009
  assert_equal "$PACKETS" 8
  assert_equal "$PACKET_SIZE_OVERRIDE" 80
  assert_equal "$PARALLEL" 9
}
test_long_leading_zeros() {
  load_core
  parse_args -c 00000000000000000000000000000000000000000000000025 -s 00000000000000000000000000000000000000000000000000 -p 00000000000000000000000000000000000000000000000031
  assert_equal "$PACKETS" 25
  assert_equal "$PACKET_SIZE_OVERRIDE" 0
  assert_equal "$PARALLEL" 31
}
test_numeric_boundaries() {
  load_core
  parse_args -c 1 -s 0 -p 1
  assert_equal "$PACKETS/$PACKET_SIZE_OVERRIDE/$PARALLEL" 1/0/1
  parse_args -c 600 -s 65535 -p 31
  assert_equal "$PACKETS/$PACKET_SIZE_OVERRIDE/$PARALLEL" 600/65535/31
}
test_invalid_arguments() {
  local flag value
  for flag in --count --size --parallel; do
    for value in '' -1 +1 1.5 1e2 '1 2' text; do
      assert_args_rejected "$flag" "$value"
    done
    assert_args_rejected "$flag"
  done
  assert_args_rejected --count 0
  assert_args_rejected --count 601
  assert_args_rejected --size 65536
  assert_args_rejected --parallel 0
  assert_args_rejected --parallel 32
  assert_args_rejected --route-protocol invalid
  assert_args_rejected --route-protocol
  assert_args_rejected --province
  assert_args_rejected --not-an-option
}
test_mode_combinations() {
  load_core
  parse_args --all --only-speedtest --intl --route --only-large
  assert_equal "$ONLY_LARGE/$ONLY_IPV4/$ONLY_IPV6" 1/1/0
  assert_equal "$TEST_ALL/$TEST_CERNET/$ROUTE_MODE/$SPEEDTEST_ENABLED/$SPEEDTEST_ONLY/$INTERNATIONAL_ENABLED/$INTERNATIONAL_ONLY" 0/0/0/0/0/0/0
}
test_international_only() {
  load_core
  parse_args --intl
  assert_equal "$INTERNATIONAL_ENABLED/$INTERNATIONAL_ONLY" 1/1
}
test_international_appended() {
  load_core
  parse_args --intl -v4
  assert_equal "$INTERNATIONAL_ENABLED/$INTERNATIONAL_ONLY" 1/0
}
test_upload_optout_order() {
  load_core
  parse_args --no-rank-upload --intl
  assert_equal "$UPLOAD_REPORT/$REPORT_UPLOAD_FORCED_OFF" 0/1
  parse_args --intl --no-rank-upload
  assert_equal "$UPLOAD_REPORT/$REPORT_UPLOAD_FORCED_OFF" 0/1
}
test_route_protocols() {
  load_core
  local protocol
  for protocol in tcp udp both; do
    parse_args --route --route-protocol "$protocol"
    assert_equal "$ROUTE_MODE/$ROUTE_PROTOCOL/$UPLOAD_REPORT" "1/$protocol/0"
  done
}

test_entry_local_arguments() {
  prepare_entry
  install_local_scripts
  bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --no-rootfs --province '北京 河北' --no-rank-upload
  assert_equal "$(cat "$R1_CASE_DIR/core.args")" $'--province\n北京 河北\n--no-rank-upload'
  [ ! -s "$R1_CASE_DIR/curl.urls" ] || fail 'local execution downloaded scripts'
}
test_entry_download_cleanup() {
  prepare_entry
  bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --no-rootfs --debug
  assert_equal "$(cat "$R1_CASE_DIR/core.args")" --debug
  assert_no_entry_temps
}
test_entry_failure_cleanup() {
  prepare_entry
  local status
  if R1_CORE_EXIT=17 bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --no-rootfs; then
    fail 'core failure was swallowed'
  else
    status=$?
  fi
  assert_equal "$status" 17
  assert_no_entry_temps
}
test_entry_download_failure() {
  prepare_entry
  local status
  if R1_CURL_EXIT=22 bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --no-rootfs; then
    fail 'download failure was swallowed'
  else
    status=$?
  fi
  assert_equal "$status" 22
  [ ! -f "$R1_CASE_DIR/core.args" ] || fail 'core ran after download failure'
  assert_no_entry_temps
}

# curl 桩以成功状态复制 fixture，覆盖 HTTP 200 但内容为空或语法无效的响应。
write_invalid_download() {
  local target="$1" mode="$2"
  case "$mode" in
    empty) : > "$target" ;;
    invalid_syntax)
      printf ': > "$R1_CASE_DIR/partial.executed"\nif then\n' > "$target"
      ;;
    *) fail "unknown download fixture: $mode" ;;
  esac
}

assert_no_download_temps() {
  local path
  for path in "$TMPDIR"/tcpquality-entry.* "$TMPDIR"/tcpquality-beta-entry.* \
    "$TMPDIR"/tcpquality-nixos.*.sh "$TMPDIR"/tcpquality-runtime.* "$TMPDIR"/tcpquality-rootfs.*; do
    [ ! -e "$path" ] || fail "download temporary path retained: $path"
  done
}

assert_script_rejected() {
  local status="$1" mode="$2" log="$3"
  [ "$status" -ne 0 ] || fail "$mode script was accepted"
  case "$mode" in
    empty) grep -q '内容为空' "$log" || fail 'empty-content diagnostic absent' ;;
    invalid_syntax) grep -q '语法无效' "$log" || fail 'invalid-syntax diagnostic absent' ;;
  esac
  [ ! -e "$R1_CASE_DIR/partial.executed" ] || fail 'script prefix ran before syntax validation'
  [ ! -e "$R1_CASE_DIR/core.args" ] || fail 'core ran after script validation failed'
  [ ! -e "$R1_CASE_DIR/rootfs.args" ] || fail 'rootfs runner ran after script validation failed'
  [ ! -s "$R1_CASE_DIR/nix.args" ] || fail 'Nix started after script validation failed'
  [ ! -s "$R1_CASE_DIR/sudo.args" ] || fail 'elevation started after script validation failed'
  assert_no_download_temps
}

assert_entry_download_rejected() {
  local route="$1" mode="$2" status=0
  prepare_entry
  local -a args=(--province '北京 河北')
  case "$route" in
    direct)
      args=(--no-rootfs "${args[@]}")
      write_invalid_download "$R1_CASE_DIR/download/core.sh" "$mode"
      ;;
    rootfs_runner) write_invalid_download "$R1_CASE_DIR/download/rootfs.sh" "$mode" ;;
    rootfs_core) write_invalid_download "$R1_CASE_DIR/download/core.sh" "$mode" ;;
    *) fail "unknown entry route: $route" ;;
  esac
  R1_FAKE_UID=0 bash "$R1_CASE_DIR/entry/runTcpQuality.sh" "${args[@]}" \
    > "$R1_CASE_DIR/download.out" 2>&1 || status=$?
  [ -s "$R1_CASE_DIR/curl.urls" ] || fail 'download validation path was not exercised'
  assert_script_rejected "$status" "$mode" "$R1_CASE_DIR/download.out"
}

test_direct_download_rejects_empty() { assert_entry_download_rejected direct empty; }
test_direct_download_rejects_invalid_syntax() { assert_entry_download_rejected direct invalid_syntax; }
test_rootfs_download_rejects_empty_runner() { assert_entry_download_rejected rootfs_runner empty; }
test_rootfs_download_rejects_invalid_runner() { assert_entry_download_rejected rootfs_runner invalid_syntax; }
test_rootfs_download_rejects_empty_core() { assert_entry_download_rejected rootfs_core empty; }
test_rootfs_download_rejects_invalid_core() { assert_entry_download_rejected rootfs_core invalid_syntax; }

test_direct_download_valid_script_preserves_arguments() {
  prepare_entry
  bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --no-rootfs --province '北京 河北' --no-rank-upload
  assert_equal "$(cat "$R1_CASE_DIR/core.args")" $'--province\n北京 河北\n--no-rank-upload'
  assert_no_download_temps
}

test_rootfs_download_valid_scripts_preserve_arguments() {
  prepare_entry
  R1_FAKE_UID=0 bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --province '北京 河北' --no-rank-upload
  assert_equal "$(cat "$R1_CASE_DIR/rootfs.args")" $'--distro\ndebian\n--\n--province\n北京 河北\n--no-rank-upload'
  assert_equal "$(wc -l < "$R1_CASE_DIR/curl.urls" | tr -d ' ')" 2
  assert_no_download_temps
}

assert_beta_download_rejected() {
  local mode="$1" status=0
  prepare_entry
  R8_ENTRY_DOWNLOAD_MODE="$mode" bash "$REPO_ROOT/runTcpQuality-beta.sh" --no-rootfs --intl \
    > "$R1_CASE_DIR/download.out" 2>&1 || status=$?
  [ -s "$R1_CASE_DIR/curl.urls" ] || fail 'beta did not download its entry'
  assert_script_rejected "$status" "$mode" "$R1_CASE_DIR/download.out"
}
test_beta_download_rejects_empty() { assert_beta_download_rejected empty; }
test_beta_download_rejects_invalid_syntax() { assert_beta_download_rejected invalid_syntax; }
test_beta_valid_download_preserves_arguments() {
  prepare_entry
  bash "$REPO_ROOT/runTcpQuality-beta.sh" --no-rootfs --province '北京 河北' --no-rank-upload
  assert_equal "$(cat "$R1_CASE_DIR/core.args")" $'--province\n北京 河北\n--no-rank-upload'
  assert_no_download_temps
}

assert_nix_stream_download_rejected() {
  local mode="$1" status=0
  prepare_entry
  write_invalid_download "$R1_CASE_DIR/download/core.sh" "$mode"
  TCPQUALITY_NIX_BOOTSTRAPPED=0 R1_FAKE_UID=0 R1_NIX_RUN_COMMAND=1 \
    bash <(cat "$0") --nix-bootstrap > "$R1_CASE_DIR/download.out" 2>&1 || status=$?
  [ -s "$R1_CASE_DIR/curl.urls" ] || fail 'Nix stream did not download core'
  assert_script_rejected "$status" "$mode" "$R1_CASE_DIR/download.out"
}
test_nix_stream_download_rejects_empty() { assert_nix_stream_download_rejected empty; }
test_nix_stream_download_rejects_invalid_syntax() { assert_nix_stream_download_rejected invalid_syntax; }
test_nix_stream_valid_download_preserves_arguments() {
  prepare_entry
  TCPQUALITY_NIX_BOOTSTRAPPED=0 R1_FAKE_UID=0 R1_NIX_RUN_COMMAND=1 \
    bash <(cat "$0") --nix-bootstrap -v4 --province '北京 河北' > "$R1_CASE_DIR/download.out" 2>&1
  assert_equal "$(cat "$R1_CASE_DIR/core.args")" $'-v4\n--province\n北京 河北'
  assert_no_download_temps
}

prepare_rootfs_target_validation() {
  prepare_entry
  # 执行实际参数解析与 TARGET_SCRIPT 校验，在权限/挂载准备之前接入目标脚本。
  sed '/^\[ "$(id -u)" -eq 0 \]/,$d' "$REPO_ROOT/runTcpQuality-rootfs.sh" \
    > "$R1_CASE_DIR/entry/runTcpQuality-rootfs.sh"
  printf '\nbash "$TARGET_SCRIPT" "$@"\n' >> "$R1_CASE_DIR/entry/runTcpQuality-rootfs.sh"
}
assert_rootfs_target_rejected() {
  local mode="$1" status=0
  prepare_rootfs_target_validation
  write_invalid_download "$R1_CASE_DIR/download/core.sh" "$mode"
  TCPQUALITY_CORE_SCRIPT="$R1_CASE_DIR/download/core.sh" \
    bash "$R1_CASE_DIR/entry/runTcpQuality-rootfs.sh" -- --province '北京 河北' \
    > "$R1_CASE_DIR/download.out" 2>&1 || status=$?
  assert_script_rejected "$status" "$mode" "$R1_CASE_DIR/download.out"
}
test_rootfs_target_rejects_empty() { assert_rootfs_target_rejected empty; }
test_rootfs_target_rejects_invalid_syntax() { assert_rootfs_target_rejected invalid_syntax; }
test_rootfs_valid_target_preserves_arguments() {
  prepare_rootfs_target_validation
  TCPQUALITY_CORE_SCRIPT="$R1_CASE_DIR/download/core.sh" \
    bash "$R1_CASE_DIR/entry/runTcpQuality-rootfs.sh" -- --province '北京 河北' --no-rank-upload
  assert_equal "$(cat "$R1_CASE_DIR/core.args")" $'--province\n北京 河北\n--no-rank-upload'
  assert_no_download_temps
}

prepare_readme_quick_start() {
  prepare_entry
  awk '
    /^```bash$/ && !seen { seen=1; inside=1; next }
    /^```$/ && inside { exit }
    inside { print }
  ' "$REPO_ROOT/README.md" | sed 's|bash TcpQuality/runTcpQuality.sh$|bash TcpQuality/runTcpQuality.sh "$@"|' > "$R1_CASE_DIR/quick-start.sh"
  [ -s "$R1_CASE_DIR/quick-start.sh" ] || fail 'README quick start is empty'
}

run_readme_quick_start() {
  (cd "$R1_CASE_DIR" && bash "$R1_CASE_DIR/quick-start.sh" "$@")
}

test_readme_clone_failure_stops_execution() {
  prepare_readme_quick_start
  local status=0
  R1_GIT_EXIT=128 run_readme_quick_start --help > "$R1_CASE_DIR/clone.out" 2>&1 || status=$?
  assert_equal "$status" 128
  [ ! -f "$R1_CASE_DIR/core.args" ] || fail 'README started core after clone failed'
  [ ! -s "$R1_CASE_DIR/curl.urls" ] || fail 'README downloaded a script after clone failed'
  [ ! -s "$R1_CASE_DIR/sudo.args" ] || fail 'README elevated after clone failed'
  assert_no_entry_temps
}
test_readme_existing_directory_stops_execution() {
  prepare_readme_quick_start
  mkdir "$R1_CASE_DIR/TcpQuality"
  printf ': > "$R1_CASE_DIR/partial.executed"\n' > "$R1_CASE_DIR/TcpQuality/runTcpQuality.sh"
  printf 'existing data\n' > "$R1_CASE_DIR/TcpQuality/keep.txt"
  local status=0
  run_readme_quick_start --help > "$R1_CASE_DIR/clone.out" 2>&1 || status=$?
  assert_equal "$status" 128
  [ ! -e "$R1_CASE_DIR/partial.executed" ] || fail 'README ran an existing entry after clone failed'
  assert_equal "$(cat "$R1_CASE_DIR/TcpQuality/keep.txt")" 'existing data'
  [ ! -s "$R1_CASE_DIR/curl.urls" ] || fail 'README downloaded scripts after destination conflict'
  [ ! -s "$R1_CASE_DIR/sudo.args" ] || fail 'README elevated after destination conflict'
  assert_no_entry_temps
}

test_readme_help_uses_cloned_core() {
  prepare_readme_quick_start
  cp "$REPO_ROOT/runTcpQuality-core.sh" "$R1_CASE_DIR/download/core.sh"
  run_readme_quick_start --help > "$R1_CASE_DIR/help.out"
  grep -q -- '--count' "$R1_CASE_DIR/help.out" || fail 'README help did not run the cloned core'
  [ ! -s "$R1_CASE_DIR/curl.urls" ] || fail 'README help replaced cloned scripts with downloads'
  [ ! -s "$R1_CASE_DIR/sudo.args" ] || fail 'README help requested elevation'
  assert_no_entry_temps
}
test_readme_rootfs_help_uses_cloned_runner() {
  prepare_readme_quick_start
  cp "$REPO_ROOT/runTcpQuality-rootfs.sh" "$R1_CASE_DIR/download/rootfs.sh"
  run_readme_quick_start --rootfs-help > "$R1_CASE_DIR/rootfs-help.out"
  grep -q -- '--distro debian|alpine' "$R1_CASE_DIR/rootfs-help.out" || fail 'README rootfs help did not run the cloned runner'
  [ ! -s "$R1_CASE_DIR/curl.urls" ] || fail 'README rootfs help replaced the cloned runner with a download'
  [ ! -s "$R1_CASE_DIR/sudo.args" ] || fail 'README rootfs help requested elevation'
  assert_no_entry_temps
}
test_rootfs_help_uses_local_runner() {
  prepare_entry
  cp "$REPO_ROOT/runTcpQuality-rootfs.sh" "$R1_CASE_DIR/entry/runTcpQuality-rootfs.sh"
  bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --rootfs-help > "$R1_CASE_DIR/help.out"
  grep -q -- '--distro debian|alpine' "$R1_CASE_DIR/help.out" || fail 'local rootfs help was not displayed'
  [ ! -s "$R1_CASE_DIR/curl.urls" ] || fail 'local rootfs help downloaded scripts'
  [ ! -s "$R1_CASE_DIR/sudo.args" ] || fail 'local rootfs help requested elevation'
}
test_rootfs_help_download_failure_cleans_up() {
  prepare_entry
  local status=0
  R1_CURL_EXIT=22 bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --rootfs-help || status=$?
  assert_equal "$status" 22
  [ ! -s "$R1_CASE_DIR/sudo.args" ] || fail 'failed rootfs help requested elevation'
  assert_no_entry_temps
}
test_rootfs_help_runner_failure_cleans_up() {
  prepare_entry
  local status=0
  R1_CORE_EXIT=17 bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --rootfs-help || status=$?
  assert_equal "$status" 17
  assert_equal "$(cat "$R1_CASE_DIR/rootfs.args")" --help
  assert_no_entry_temps
}
test_rootfs_help_rejects_empty_runner() {
  prepare_entry
  : > "$R1_CASE_DIR/download/rootfs.sh"
  local status=0
  bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --rootfs-help > "$R1_CASE_DIR/help.out" 2>&1 || status=$?
  assert_equal "$status" 1
  assert_no_entry_temps
}
test_rootfs_help_rejects_invalid_runner_before_execution() {
  prepare_entry
  printf ': > "$R1_CASE_DIR/partial.executed"\nif then\n' > "$R1_CASE_DIR/download/rootfs.sh"
  local status=0
  bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --rootfs-help > "$R1_CASE_DIR/help.out" 2>&1 || status=$?
  assert_equal "$status" 2
  [ ! -f "$R1_CASE_DIR/partial.executed" ] || fail 'rootfs help executed a runner with invalid syntax'
  assert_no_entry_temps
}

assert_readme_entry_flow() {
  local system="$1" uid="$2" status=0
  shift 2
  prepare_readme_quick_start
  R1_FAKE_SYSTEM="$system" R1_FAKE_UID="$uid" R1_CORE_EXIT=17 \
    run_readme_quick_start "$@" > "$R1_CASE_DIR/quick-start.out" 2>&1 || status=$?
  assert_equal "$status" 17
  if [ "$system" = Linux ] && [ "${1:-}" != --no-rootfs ]; then
    assert_equal "$(cat "$R1_CASE_DIR/rootfs.args")" $'--distro\ndebian\n--\n-v4'
    [ "$uid" -eq 0 ] || [ -s "$R1_CASE_DIR/sudo.args" ] || fail 'README rootfs did not elevate'
  else
    assert_equal "$(cat "$R1_CASE_DIR/core.args")" -v4
    assert_equal "$(cat "$R1_CASE_DIR/raw-base")" https://raw.githubusercontent.com/bobvhfhh/TcpQuality/main
    [ ! -s "$R1_CASE_DIR/sudo.args" ] || fail 'README direct core flow requested rootfs elevation'
  fi
  [ ! -s "$R1_CASE_DIR/curl.urls" ] || fail 'README entry flow downloaded scripts already in the clone'
  assert_no_entry_temps
}
test_readme_rootfs_sudo_flow() { assert_readme_entry_flow Linux 1000 -v4; }
test_readme_rootfs_root_flow() { assert_readme_entry_flow Linux 0 -v4; }
test_readme_no_rootfs_flow() { assert_readme_entry_flow Linux 1000 --no-rootfs -v4; }
test_readme_non_linux_flow() { assert_readme_entry_flow Darwin 1000 -v4; }
test_entry_rootfs_cleanup() {
  prepare_entry
  R1_FAKE_UID=0 bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --rootfs-distro alpine --debug-rootfs --allow-speedtest-staged -- -v6 --intl
  assert_equal "$(cat "$R1_CASE_DIR/rootfs.args")" $'--distro\nalpine\n--keep\n--allow-speedtest\n--\n-v6\n--intl'
  assert_no_entry_temps
}
test_sudo_preserves_local_scripts() {
  prepare_entry
  install_local_scripts
  bash "$R1_CASE_DIR/entry/runTcpQuality.sh" -v4 --province '北京 河北'
  assert_equal "$(cat "$R1_CASE_DIR/core-path")" "$R1_CASE_DIR/entry/runTcpQuality-core.sh"
  [ ! -s "$R1_CASE_DIR/curl.urls" ] || fail 'sudo execution replaced local scripts with downloads'
  assert_no_entry_temps
}
test_sudo_process_substitution_cleanup() {
  prepare_entry
  bash <(cat "$R1_CASE_DIR/entry/runTcpQuality.sh") --debug
  assert_equal "$(cat "$R1_CASE_DIR/rootfs.args")" $'--distro\ndebian\n--\n--debug'
  assert_no_entry_temps
}
test_sudo_failure_cleanup() {
  prepare_entry
  local status
  if R1_SUDO_EXIT=19 bash <(cat "$R1_CASE_DIR/entry/runTcpQuality.sh"); then
    fail 'sudo failure was swallowed'
  else
    status=$?
  fi
  assert_equal "$status" 19
  assert_no_entry_temps
}
test_entry_help_without_dependencies() {
  prepare_entry
  cp "$REPO_ROOT/runTcpQuality-core.sh" "$R1_CASE_DIR/entry/runTcpQuality-core.sh"
  bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --help > "$R1_CASE_DIR/help.out"
  grep -q -- '--count' "$R1_CASE_DIR/help.out" || fail 'help output missing'
  [ ! -s "$R1_CASE_DIR/sudo.args" ] || fail 'help requested elevation'
  [ ! -s "$R1_CASE_DIR/curl.urls" ] || fail 'local help downloaded dependencies'
}
test_entry_distro_rejected() {
  prepare_entry
  if bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --rootfs-distro invalid; then
    fail 'invalid distro accepted'
  fi
  [ ! -s "$R1_CASE_DIR/sudo.args" ] || fail 'invalid distro requested elevation'
  [ ! -s "$R1_CASE_DIR/curl.urls" ] || fail 'invalid distro downloaded scripts'
}
test_entry_raw_base_fallback() {
  prepare_entry
  TCPQUALITY_RAW_BASE=file:///invalid bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --no-rootfs
  assert_equal "$(cat "$R1_CASE_DIR/raw-base")" https://raw.githubusercontent.com/bobvhfhh/TcpQuality/main
}
test_entry_default_downloads_fork_core() {
  prepare_entry
  unset TCPQUALITY_RAW_BASE
  bash "$R1_CASE_DIR/entry/runTcpQuality.sh" --no-rootfs --count 5
  assert_equal "$(cat "$R1_CASE_DIR/core.args")" $'--count\n5'
  assert_equal "$(cat "$R1_CASE_DIR/curl.urls")" https://raw.githubusercontent.com/bobvhfhh/TcpQuality/main/runTcpQuality-core.sh
  assert_no_entry_temps
}
test_entry_non_linux_fallback() {
  prepare_entry
  install_local_scripts
  R1_FAKE_SYSTEM=Darwin bash "$R1_CASE_DIR/entry/runTcpQuality.sh" -v4
  assert_equal "$(cat "$R1_CASE_DIR/core.args")" -v4
  [ ! -s "$R1_CASE_DIR/sudo.args" ] || fail 'non-Linux fallback requested rootfs elevation'
}
test_beta_exit_and_cleanup() {
  prepare_entry
  local status path
  if R1_CORE_EXIT=17 bash "$REPO_ROOT/runTcpQuality-beta.sh" --no-rootfs --intl; then
    fail 'beta swallowed core failure'
  else
    status=$?
  fi
  assert_equal "$status" 17
  assert_equal "$(cat "$R1_CASE_DIR/raw-base")" https://raw.githubusercontent.com/ibsgss/TcpQuality/v1beta
  for path in "$TMPDIR"/tcpquality-beta-entry.*; do
    [ ! -e "$path" ] || fail 'beta temporary directory retained'
  done
  assert_no_entry_temps
}

test_nix_failure_cleanup() {
  load_core
  is_nixos() { return 0; }
  # 引导仍调用实际 mktemp；仅把其 /tmp 模板限制到本用例目录。
  mktemp() { command mktemp "$TMPDIR/tcpquality-nixos.XXXXXX.sh"; }
  local status path
  if TCPQUALITY_NIX_BOOTSTRAPPED=0 R1_FAKE_UID=0 R1_NIX_EXIT=23 bash "$0" --nix-bootstrap > "$R1_CASE_DIR/nix.out" 2>&1; then
    fail 'Nix failure was swallowed'
  else
    status=$?
  fi
  assert_equal "$status" 23
  for path in "$TMPDIR"/tcpquality-nixos.*.sh; do
    [ ! -e "$path" ] || fail "Nix temporary script retained: $path"
  done
}
test_nix_success_cleanup() {
  local path
  TCPQUALITY_NIX_BOOTSTRAPPED=0 R1_FAKE_UID=0 R1_NIX_EXIT=0 \
    bash "$0" --nix-bootstrap > "$R1_CASE_DIR/nix.out" 2>&1
  for path in "$TMPDIR"/tcpquality-nixos.*.sh; do
    [ ! -e "$path" ] || fail "Nix temporary script retained after success: $path"
  done
}
test_nix_download_failure_cleanup() {
  prepare_entry
  local status path
  if TCPQUALITY_NIX_BOOTSTRAPPED=0 R1_FAKE_UID=0 R1_CURL_EXIT=22 \
    bash <(cat "$0") --nix-bootstrap > "$R1_CASE_DIR/nix.out" 2>&1; then
    fail 'Nix bootstrap swallowed script download failure'
  else
    status=$?
  fi
  assert_equal "$status" 22
  [ ! -s "$R1_CASE_DIR/nix.args" ] || fail 'Nix ran after script download failed'
  for path in "$TMPDIR"/tcpquality-nixos.*.sh; do
    [ ! -e "$path" ] || fail "Nix temporary script retained after download failure: $path"
  done
}
test_nix_streamed_script() {
  prepare_entry
  local status
  if TCPQUALITY_NIX_BOOTSTRAPPED=0 R1_FAKE_UID=0 R1_NIX_EXIT=23 R1_NIX_CAPTURE=1 \
    bash <(cat "$0") --nix-bootstrap > "$R1_CASE_DIR/nix.out" 2>&1; then
    fail 'Nix failure was swallowed'
  else
    status=$?
  fi
  assert_equal "$status" 23
  cmp "$R1_CASE_DIR/download/core.sh" "$R1_CASE_DIR/nix-script" || fail 'streamed Nix bootstrap used an incomplete script'
  assert_equal "$(cat "$R1_CASE_DIR/curl.urls")" https://raw.githubusercontent.com/bobvhfhh/TcpQuality/main/runTcpQuality-core.sh
}
test_nix_sudo_failure_cleanup() {
  local status path
  if TCPQUALITY_NIX_BOOTSTRAPPED=0 R1_FAKE_UID=1000 R1_NIX_RUN_COMMAND=1 R1_SUDO_EXIT=19 \
    bash "$0" --nix-bootstrap > "$R1_CASE_DIR/nix.out" 2>&1; then
    fail 'Nix sudo failure was swallowed'
  else
    status=$?
  fi
  assert_equal "$status" 19
  for path in "$TMPDIR"/tcpquality-nixos.*.sh; do
    [ ! -e "$path" ] || fail "Nix temporary script retained after sudo failure: $path"
  done
}
test_nix_help_skips_bootstrap() {
  load_core
  is_nixos() { return 0; }
  TCPQUALITY_NIX_BOOTSTRAPPED=0
  bootstrap_nixos_environment --help
  [ ! -s "$R1_CASE_DIR/nix.args" ] || fail 'Nix executed for help'
}
test_existing_dependencies_skip_install() {
  load_core
  curl() { :; }; nping() { :; }; traceroute() { :; }
  iperf3() { :; }; jq() { :; }; ss() { :; }
  check_curl; check_nping; check_traceroute; check_iperf3
  [ ! -s "$R1_CASE_DIR/package-manager.args" ] || fail 'existing tools triggered installation'
}
test_missing_dependency_fails() {
  local status
  if bash "$0" --missing-dependency > "$R1_CASE_DIR/dependency.out" 2>&1; then
    fail 'missing required command was accepted'
  else
    status=$?
  fi
  assert_equal "$status" 1
  grep -q tcpquality-nonexistent "$R1_CASE_DIR/dependency.out" || fail 'missing command diagnostic absent'
}
test_raw_socket_requires_root() {
  local status
  if bash "$0" --raw-privilege > "$R1_CASE_DIR/privilege.out" 2>&1; then
    fail 'unprivileged raw socket probing was accepted'
  else
    status=$?
  fi
  assert_equal "$status" 1
  grep -q root "$R1_CASE_DIR/privilege.out" || fail 'root privilege diagnostic absent'
}
test_optional_nexttrace() {
  load_core
  command() {
    if [ "${1:-}:${2:-}" = -v:nexttrace-tiny ]; then return 1; fi
    builtin command "$@"
  }
  if check_nexttrace; then fail 'missing optional nexttrace was marked available'; fi
}
test_rhel_ss_package() {
  load_core
  is_nixos() { return 1; }
  iperf3() { :; }; jq() { :; }
  init_privilege
  # 隐藏宿主包管理器，仅提供该用例的 dnf/yum。
  command() {
    case "${1:-}:${2:-}" in
      -v:apt-get|-v:apk|-v:pacman|-v:brew|-v:ss)
        if [ "${2:-}" = ss ] && [ -f "$R1_CASE_DIR/ss-installed" ]; then return 0; fi
        return 1 ;;
      -v:dnf) [ "$R1_PACKAGE_MANAGER" = dnf ]; return ;;
      -v:yum) [ "$R1_PACKAGE_MANAGER" = yum ]; return ;;
    esac
    builtin command "$@"
  }
  check_iperf3
  [ -f "$R1_CASE_DIR/ss-installed" ] || fail 'ss dependency was not installed'
}
test_dnf_ss_package() { R1_PACKAGE_MANAGER=dnf; export R1_PACKAGE_MANAGER; test_rhel_ss_package; }
test_yum_ss_package() { R1_PACKAGE_MANAGER=yum; export R1_PACKAGE_MANAGER; test_rhel_ss_package; }

test_memory_fallback() {
  load_core
  assert_equal "$(detect_memory_mb "$R1_CASE_DIR/no-proc")" '512 512'
}
test_cgroup_ancestor_memory() {
  load_core
  local proc="$R1_CASE_DIR/proc" mount="$R1_CASE_DIR/group memory"
  mkdir -p "$proc/self" "$mount/parent/child"
  printf 'MemTotal: 1048576 kB\nMemAvailable: 786432 kB\n' > "$proc/meminfo"
  printf '0::/parent/child\n' > "$proc/self/cgroup"
  printf '36 25 0:28 / %s rw - cgroup2 cgroup rw\n' "${mount// /\\040}" > "$proc/self/mountinfo"
  printf '268435456\n' > "$mount/parent/memory.max"
  printf '201326592\n' > "$mount/parent/memory.current"
  printf '134217728\n' > "$mount/parent/child/memory.max"
  printf '33554432\n' > "$mount/parent/child/memory.current"
  assert_equal "$(detect_memory_mb "$proc")" '128 64'
}
test_cgroup_v1_memory() {
  load_core
  local proc="$R1_CASE_DIR/proc" mount="$R1_CASE_DIR/cgroup"
  mkdir -p "$proc/self" "$mount/child"
  printf 'MemTotal: 1048576 kB\nMemAvailable: 786432 kB\n' > "$proc/meminfo"
  printf '7:cpu,memory:/slice/child\n' > "$proc/self/cgroup"
  printf '36 25 0:28 /slice %s rw - cgroup cgroup rw,memory\n' "$mount" > "$proc/self/mountinfo"
  printf '9223372036854771712\n' > "$mount/memory.limit_in_bytes"
  printf '0\n' > "$mount/memory.usage_in_bytes"
  printf '67108864\n' > "$mount/child/memory.limit_in_bytes"
  printf '70000000\n' > "$mount/child/memory.usage_in_bytes"
  assert_equal "$(detect_memory_mb "$proc")" '64 0'
}
test_auto_parallel_limits() {
  load_core
  local test_memory_available expected
  detect_memory_mb() { printf '1024 %s\n' "$test_memory_available"; }
  while read -r test_memory_available expected; do
    assert_equal "$(auto_parallel_by_memory)" "$expected"
  done <<'EOF'
0 1
64 1
80 1
128 4
559 30
560 31
1024 31
EOF
  test_memory_available=128
  PARALLEL=20; PARALLEL_EXPLICIT=1
  apply_auto_parallel
  assert_equal "$PARALLEL" 4
  PARALLEL=2
  apply_auto_parallel
  assert_equal "$PARALLEL" 2
}

if [ "${1:-}" = --nix-bootstrap ]; then
  # 只加载真实 Nix 引导定义，避免主流程初始化创建结果目录。
  source <(sed '/^bootstrap_nixos_environment /,$d' "$CORE_SOURCE")
  is_nixos() { return 0; }
  mktemp() { command mktemp "$TMPDIR/tcpquality-nixos.XXXXXX.sh"; }
  shift
  [ "$#" -gt 0 ] || set -- -v4
  bootstrap_nixos_environment "$@"
  fail 'Nix bootstrap returned to the original main process'
fi
if [ "${1:-}" = --missing-dependency ]; then
  load_core
  is_nixos() { return 0; }
  check_command tcpquality-nonexistent nonexistent x x x x x x
  exit 0
fi
if [ "${1:-}" = --raw-privilege ]; then
  load_core
  require_raw_socket_privilege
  exit 0
fi

if [ "${1:-}" = --case ]; then
  "$2"
  exit 0
fi

mkdir -p "$REPO_ROOT/artifacts/test-runs"
RUN_DIR=$(mktemp -d "$REPO_ROOT/artifacts/test-runs/entry-and-args.XXXXXX")
mkdir -p "$RUN_DIR/bin"

# 外部网络、Git 克隆、提权和包安装全部由可控命令桩接管。
cat > "$RUN_DIR/bin/git" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" > "$R1_CASE_DIR/git.args"
[ "$#" -eq 6 ] && [ "$1" = clone ] && [ "$2" = --depth ] && [ "$3" = 1 ] &&
  [ "$4" = --branch ] && [ "$5" = main ] &&
  [ "$6" = https://github.com/bobvhfhh/TcpQuality.git ] || exit 90
[ ! -e TcpQuality ] || exit 128
[ "${R1_GIT_EXIT:-0}" -eq 0 ] || exit "$R1_GIT_EXIT"
mkdir TcpQuality
cp "$R1_CASE_DIR/entry/runTcpQuality.sh" TcpQuality/runTcpQuality.sh
cp "$R1_CASE_DIR/download/core.sh" TcpQuality/runTcpQuality-core.sh
cp "$R1_CASE_DIR/download/rootfs.sh" TcpQuality/runTcpQuality-rootfs.sh
EOF
cat > "$RUN_DIR/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -eu
url= output=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) output=$2; shift 2 ;;
    http://*|https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
printf '%s\n' "$url" >> "$R1_CASE_DIR/curl.urls"
if [[ "$url" = */runTcpQuality.sh ]]; then
  case "${R8_ENTRY_DOWNLOAD_MODE:-success}" in
    http_failure) exit 22 ;;
    partial_failure)
      printf ': > "$R1_CASE_DIR/partial.executed"\n' > "$output"
      exit 18
      ;;
    empty) : > "$output"; exit 0 ;;
    invalid_syntax)
      printf ': > "$R1_CASE_DIR/partial.executed"\nif then\n' > "$output"
      exit 0
      ;;
  esac
fi
[ "${R1_CURL_EXIT:-0}" -eq 0 ] || exit "$R1_CURL_EXIT"
case "$url" in
  */runTcpQuality-core.sh) cp "$R1_CASE_DIR/download/core.sh" "$output" ;;
  */runTcpQuality-rootfs.sh) cp "$R1_CASE_DIR/download/rootfs.sh" "$output" ;;
  */runTcpQuality.sh) cp "$R1_CASE_DIR/entry/runTcpQuality.sh" "$output" ;;
  *) exit 90 ;;
esac
EOF
cat > "$RUN_DIR/bin/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$R1_CASE_DIR/sudo.args"
[ "${R1_SUDO_EXIT:-0}" -eq 0 ] || exit "$R1_SUDO_EXIT"
[ "${1:-}" != -E ] || shift
export R1_FAKE_UID=0
exec "$@"
EOF
cat > "$RUN_DIR/bin/nix" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$R1_CASE_DIR/nix.args"
while [ "$#" -gt 0 ] && [ "$1" != --command ]; do shift; done
[ "$#" -eq 0 ] || shift
if [ "${R1_NIX_CAPTURE:-0}" -eq 1 ]; then cp "$2" "$R1_CASE_DIR/nix-script"; fi
if [ "${R1_NIX_RUN_COMMAND:-0}" -eq 1 ]; then exec "$@"; fi
exit "${R1_NIX_EXIT:-0}"
EOF
cat > "$RUN_DIR/bin/id" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${R1_FAKE_UID:-1000}"
EOF
cat > "$RUN_DIR/bin/uname" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${R1_FAKE_SYSTEM:-Linux}"
EOF
for manager in apt-get dnf yum apk pacman brew; do
  cat > "$RUN_DIR/bin/$manager" <<'EOF'
#!/usr/bin/env bash
printf '%s %s\n' "${0##*/}" "$*" >> "$R1_CASE_DIR/package-manager.args"
if [ "${0##*/}" = "${R1_PACKAGE_MANAGER:-}" ] && [ "${*: -1}" = iproute ]; then
  : > "$R1_CASE_DIR/ss-installed"
  exit 0
fi
exit 90
EOF
done
chmod +x "$RUN_DIR/bin/"*
export PATH="$RUN_DIR/bin:$PATH"
export R1_REPO_ROOT="$REPO_ROOT"
export TCPQUALITY_NIX_BOOTSTRAPPED=1

tests=(
  test_count_overflow test_size_overflow test_parallel_overflow
  test_decimal_arguments test_long_leading_zeros test_numeric_boundaries
  test_invalid_arguments test_mode_combinations test_international_only
  test_international_appended test_upload_optout_order test_route_protocols
  test_entry_local_arguments test_entry_download_cleanup test_entry_failure_cleanup
  test_entry_download_failure
  test_direct_download_rejects_empty test_direct_download_rejects_invalid_syntax
  test_direct_download_valid_script_preserves_arguments
  test_rootfs_download_rejects_empty_runner test_rootfs_download_rejects_invalid_runner
  test_rootfs_download_rejects_empty_core test_rootfs_download_rejects_invalid_core
  test_rootfs_download_valid_scripts_preserve_arguments
  test_beta_download_rejects_empty test_beta_download_rejects_invalid_syntax
  test_beta_valid_download_preserves_arguments
  test_nix_stream_download_rejects_empty test_nix_stream_download_rejects_invalid_syntax
  test_nix_stream_valid_download_preserves_arguments
  test_rootfs_target_rejects_empty test_rootfs_target_rejects_invalid_syntax
  test_rootfs_valid_target_preserves_arguments
  test_readme_clone_failure_stops_execution test_readme_existing_directory_stops_execution
  test_readme_help_uses_cloned_core test_readme_rootfs_help_uses_cloned_runner
  test_rootfs_help_uses_local_runner test_rootfs_help_download_failure_cleans_up
  test_rootfs_help_runner_failure_cleans_up
  test_rootfs_help_rejects_empty_runner test_rootfs_help_rejects_invalid_runner_before_execution
  test_readme_rootfs_sudo_flow test_readme_rootfs_root_flow test_readme_no_rootfs_flow test_readme_non_linux_flow
  test_entry_rootfs_cleanup test_sudo_preserves_local_scripts
  test_sudo_process_substitution_cleanup test_sudo_failure_cleanup
  test_entry_help_without_dependencies test_entry_distro_rejected test_entry_raw_base_fallback
  test_entry_default_downloads_fork_core
  test_entry_non_linux_fallback test_beta_exit_and_cleanup test_nix_failure_cleanup
  test_nix_success_cleanup test_nix_download_failure_cleanup test_nix_streamed_script
  test_nix_sudo_failure_cleanup test_nix_help_skips_bootstrap
  test_existing_dependencies_skip_install test_missing_dependency_fails
  test_raw_socket_requires_root test_optional_nexttrace test_dnf_ss_package test_yum_ss_package
  test_memory_fallback test_cgroup_ancestor_memory test_cgroup_v1_memory test_auto_parallel_limits
)
if [ "$#" -gt 0 ]; then tests=("$@"); fi

passed=0; failed=0
for test_name in "${tests[@]}"; do
  export R1_CASE_DIR="$RUN_DIR/$test_name"
  export TMPDIR="$R1_CASE_DIR/tmp"
  mkdir -p "$TMPDIR"
  if bash "$0" --case "$test_name" > "$R1_CASE_DIR/output.log" 2>&1; then
    status=0
  else
    status=$?
  fi
  if [ "$status" -eq 0 ]; then
    printf 'PASS %s\n' "$test_name"
    passed=$((passed + 1))
  else
    printf 'FAIL %s (exit %s)\n' "$test_name" "$status"
    cat "$R1_CASE_DIR/output.log"
    failed=$((failed + 1))
  fi
done
printf '\n%s passed; %s failed\nArtifacts: %s\n' "$passed" "$failed" "$RUN_DIR"
[ "$failed" -eq 0 ]
