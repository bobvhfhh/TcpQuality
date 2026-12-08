#!/usr/bin/env bash
# 核心探测、预检和并发回归；nping、路由与 DNS 均使用本地命令桩。
set -euo pipefail

REPO_ROOT=${R3_REPO_ROOT:-$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}
CORE_SOURCE=${R3_CORE_SOURCE:-$REPO_ROOT/runTcpQuality-core.sh}

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_equal() { [ "$1" = "$2" ] || fail "expected <$2>, got <$1>"; }

load_core() {
  source <(sed '/^bootstrap_nixos_environment /d; /^parse_args /,$d' "$CORE_SOURCE")
  trap - EXIT
  PACKETS=1
  # 普通探测用例走无 stdbuf 的真实回退分支；coproc 单独验证。
  command() {
    if [ "${1:-}:${2:-}" = -v:stdbuf ]; then return 1; fi
    builtin command "$@"
  }
  get_ipv6_route() { return 1; }
  resolve_first_public_ipv4() { printf '8.8.8.8\n'; }
  resolve_first_public_ipv6() { printf '2001:4860::1\n'; }
  curl() { fail 'unexpected network request'; }
  ping() { fail 'unexpected network probe'; }
  show_progress() { :; }
  nping() { fixture_nping "$@"; }
}

fixture_nping() {
  local family=4 port=80 source_port=0 seq=0 payload=0 count=1 l2=0 target=
  local mode=${R3_NPING_MODE:-success} call rcv stamp=0.0200 ack
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -6) family=6; shift ;;
      --tcp|-v2) shift ;;
      -p) port=$2; shift 2 ;;
      -g) source_port=$2; shift 2 ;;
      --seq) seq=$2; shift 2 ;;
      --data-length) payload=$2; shift 2 ;;
      -c) count=$2; shift 2 ;;
      -e) l2=1; shift 2 ;;
      --flags|-S|--source-mac|--dest-mac) shift 2 ;;
      *) target=$1; shift ;;
    esac
  done
  printf '%s|%s|%s|%s|%s|%s|%s\n' "$target" "$family" "$port" "$payload" "$l2" "$seq" "$count" >> "$R3_CASE_DIR/nping.calls"
  case "$port" in ''|*[!0-9]*) printf 'Invalid port\n' >&2; return 2 ;; esac
  if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then printf 'Invalid port\n' >&2; return 2; fi
  call=$(awk -F'|' -v ip="$target" '$1 == ip { n++ } END { print n+0 }' "$R3_CASE_DIR/nping.calls")
  case "${R3_PATTERN:-}:$target" in
    weighted:8.8.8.8|backup_error:8.8.8.8) [ "$call" -le 2 ] || mode=loss ;;
    weighted:1.1.1.1) stamp=0.0500; [ "$call" -le 3 ] || mode=loss ;;
    primary_down:8.8.8.8) mode=loss ;;
    backup_error:1.1.1.1) mode=error_plain ;;
    precheck_down:9.9.9.9) mode=loss ;;
  esac
  case "$mode:$l2" in
    l2_success:0) mode=loss ;;
    l2_recovers_error:0) mode=error_summary ;;
    l2_success:1|l2_recovers_error:1) mode=success ;;
  esac
  if [ "$mode" = error_plain ]; then printf 'nping fixture error\n' >&2; return 2; fi
  rcv=$count
  ack=$((seq + 1))
  [ "$mode" != wrong_ack ] || ack=$((seq + 5))
  [ "$mode" != payload_ack ] || ack=$((seq + 1 + payload))
  local source=1.0.0.1 sent_time=0.0100 reply_target=$target
  [ "$family" != 6 ] || source=2001:4860::2
  [ "$mode" != malformed_time ] || sent_time=invalid
  [ "$mode" != wrong_tuple ] || reply_target=9.9.9.9
  printf 'SENT (%ss) TCP [%s:%s > %s:%s S seq=%s win=1480 csum=0x0000] IP [ttl=64 iplen=40]\n' \
    "$sent_time" "$source" "$source_port" "$target" "$port" "$seq"
  if [ "$mode" = loss ]; then
    rcv=0
  else
    printf 'RCVD (%ss) TCP [%s:%s > %s:%s SA seq=900 ack=%s win=65535 csum=0x0000] IP [ttl=64 iplen=40]\n' \
      "$stamp" "$reply_target" "$port" "$source" "$source_port" "$ack"
  fi
  printf 'Raw packets sent: %s (40B) | Rcvd: %s (40B) | Lost: 0 (0.00%%)\n' "$count" "$rcv"
  [ "$mode" != error_summary ] || return 3
}

assert_size() {
  load_core
  parse_args -c 1 -s "$3"
  local result
  result=$(probe_target "$1" "$2" 北京 电信 node.example "$4" 443)
  assert_equal "${result%%|*}" OK
  assert_equal "$(cut -d'|' -f4 "$R3_CASE_DIR/nping.calls")" "$5"
}

test_size_cdn4() { assert_size cdn4 4 1200 8.8.8.8 1160; }
test_size_cdn6() { assert_size cdn6 6 1200 2001:4860::1 1140; }
test_size_cernet() { assert_size cernet 4 1200 8.8.8.8 1160; }
test_size_cernet2() { assert_size cernet2 6 1200 2001:4860::1 1140; }
test_size_zero() { assert_size cdn4 4 0 8.8.8.8 0; }
test_size_below_header() { assert_size cdn6 6 1 2001:4860::1 0; }
test_size_maximum() { assert_size cdn6 6 65535 2001:4860::1 65475; }
test_default_size() {
  load_core
  assert_equal "$PACKET_SIZE_OVERRIDE" 0
  probe_target cdn4 4 北京 电信 node.example 8.8.8.8 80 > "$R3_CASE_DIR/result"
  assert_equal "$(cut -d'|' -f4 "$R3_CASE_DIR/nping.calls")" 0
}

test_probe_count_and_rtt() {
  load_core
  parse_args -c 3
  assert_equal "$(probe_target cdn4 4 北京 电信 node.example 8.8.8.8 80)" 'OK|北京|电信|node.example|8.8.8.8|3|3|0.00|10.000'
  assert_equal "$(wc -l < "$R3_CASE_DIR/nping.calls" | tr -d ' ')" 3
}
test_probe_loss() {
  load_core
  R3_NPING_MODE=loss
  assert_equal "$(probe_target cdn4 4 北京 电信 node.example 8.8.8.8 80)" 'OK|北京|电信|node.example|8.8.8.8|1|0|100.00|0'
}
test_probe_wrong_tuple() {
  load_core
  R3_NPING_MODE=wrong_tuple
  assert_equal "$(probe_target cdn4 4 北京 电信 node.example 8.8.8.8 80)" 'OK|北京|电信|node.example|8.8.8.8|1|0|100.00|0'
}
test_probe_wrong_ack() {
  load_core
  R3_NPING_MODE=wrong_ack
  assert_equal "$(probe_target cdn4 4 北京 电信 node.example 8.8.8.8 80)" 'OK|北京|电信|node.example|8.8.8.8|1|0|100.00|0'
}
test_probe_payload_ack() {
  load_core
  PACKET_SIZE_OVERRIDE=1200
  R3_NPING_MODE=payload_ack
  assert_equal "$(probe_target internet 4 北京 电信 node.example 8.8.8.8 80)" 'OK|北京|电信|node.example|8.8.8.8|1|1|0.00|10.000'
}
test_probe_nonzero_exit() {
  load_core
  R3_NPING_MODE=error_summary
  assert_equal "$(probe_target cdn4 4 北京 电信 node.example 8.8.8.8 80)" 'FAIL|北京|电信|node.example|8.8.8.8|0|0|100.00|NPING_ERROR'
}
test_probe_malformed_time() {
  load_core
  R3_NPING_MODE=malformed_time
  assert_equal "$(probe_target cdn4 4 北京 电信 node.example 8.8.8.8 80)" 'OK|北京|电信|node.example|8.8.8.8|1|0|100.00|0'
}
test_probe_missing_nping() {
  load_core
  nping() { printf 'nping: command not found\n' >&2; return 127; }
  assert_equal "$(probe_target cdn4 4 北京 电信 node.example 8.8.8.8 80)" 'FAIL|北京|电信|node.example|8.8.8.8|0|0|100.00|NPING_ERROR'
}
test_probe_invalid_ports() {
  load_core
  local port
  for port in text 0 65536; do
    assert_equal "$(probe_target cdn4 4 北京 电信 node.example 8.8.8.8 "$port")" 'FAIL|北京|电信|node.example|8.8.8.8|0|0|100.00|NPING_ERROR'
  done
}
test_probe_missing_ip() {
  load_core
  assert_equal "$(probe_target cdn4 4 北京 电信 node.example '' 80)" 'FAIL|北京|电信|node.example|GETNODES|0|0|100.00|0'
  [ ! -e "$R3_CASE_DIR/nping.calls" ] || fail 'empty IP reached nping'
}

test_combine_weighted_rtt() {
  load_core
  assert_equal "$(combine_probe_results 'OK|北京|电信|node.example|8.8.8.8|4|2|50.00|10.000' 'OK|北京|电信|backup.example|1.1.1.1|4|3|25.00|40.000')" \
    'OK|北京|电信|node.example|8.8.8.8|8|5|37.50|28.000'
}
test_backup_combined_result() {
  load_core
  PACKETS=4
  R3_PATTERN=weighted
  test_one cdn4 4 北京 电信 node.example 1 8.8.8.8 80 backup.example 1.1.1.1 443
  assert_equal "$(cat "$RESULT_DIR/cdn4_1")" 'OK|北京|电信|node.example|8.8.8.8|8|5|37.50|28.000'
}
test_backup_replaces_failed_primary() {
  load_core
  R3_PATTERN=primary_down
  test_one cdn4 4 北京 电信 node.example 1 8.8.8.8 80 backup.example 1.1.1.1 443
  assert_equal "$(cat "$RESULT_DIR/cdn4_1")" 'OK|北京|电信|backup.example|1.1.1.1|1|1|0.00|10.000'
}
test_backup_failure_preserves_primary() {
  load_core
  PACKETS=4
  R3_PATTERN=backup_error
  test_one cdn4 4 北京 电信 node.example 1 8.8.8.8 80 backup.example 1.1.1.1 443
  assert_equal "$(cat "$RESULT_DIR/cdn4_1")" 'OK|北京|电信|node.example|8.8.8.8|4|2|50.00|10.000'
}
test_debug_write_failure() {
  load_core
  DEBUG_MODE=1
  R3_PATTERN=primary_down
  mkdir "$RESULT_DIR/backup_retry_meta.txt"
  test_one cdn4 4 北京 电信 node.example 1 8.8.8.8 80 backup.example 1.1.1.1 443
  assert_equal "$(cat "$RESULT_DIR/cdn4_1")" 'OK|北京|电信|backup.example|1.1.1.1|1|1|0.00|10.000'
}

test_large_precheck_scope() {
  load_core
  PACKETS=3
  PACKET_SIZE_OVERRIDE=80
  LARGE_PACKET_PRECHECK_PACKETS=4
  large_packet_precheck
  assert_equal "$PACKETS/$PACKET_SIZE_OVERRIDE/$LARGE_PACKET_FIREWALL_LIMITED/$LARGE_PACKET_PRECHECK_LOSS" '3/80/0/0.00'
  assert_equal "$(wc -l < "$R3_CASE_DIR/nping.calls" | tr -d ' ')" 4
  assert_equal "$(cut -d'|' -f4 "$R3_CASE_DIR/nping.calls" | sort -u)" 1160
}
test_large_precheck_failure() {
  load_core
  R3_NPING_MODE=error_plain
  if large_packet_precheck; then fail 'failed large-packet precheck accepted'; fi
  assert_equal "$LARGE_PACKET_FIREWALL_LIMITED/$LARGE_PACKET_PRECHECK_LOSS" '1/100.00'
}
test_large_precheck_dns_failure() {
  load_core
  resolve_first_public_ipv4() { return 1; }
  if large_packet_precheck; then fail 'precheck accepted missing IP'; fi
  assert_equal "$LARGE_PACKET_FIREWALL_LIMITED/$LARGE_PACKET_PRECHECK_LOSS" '1/100.00'
  [ ! -e "$R3_CASE_DIR/nping.calls" ] || fail 'precheck probed empty IP'
}
test_large_background_scope() {
  load_core
  parse_args -c 8 -s 600
  test_large_one large4 4 北京 电信 node.example 1 8.8.8.8 80 &
  wait
  assert_equal "$PACKETS/$PACKET_SIZE_OVERRIDE" '8/600'
  assert_equal "$(cut -d'|' -f6-9 "$RESULT_DIR/large4_1")" '8|8|0.00|10.000'
  assert_equal "$(awk -F'|' '$4 >= 860 { big++ } $4 <= 440 { small++ } END { print big "/" small "/" NR }' "$R3_CASE_DIR/nping.calls")" '6/2/8'
}

mock_ipv6_route() {
  get_ipv6_route() { printf 'eth-fixture|2001:4860::2|00:11:22:33:44:55|00:11:22:33:44:66\n'; }
}
test_ipv6_l2_retry() {
  load_core
  mock_ipv6_route
  PACKETS=2
  R3_NPING_MODE=l2_success
  assert_equal "$(probe_target cdn6 6 北京 电信 node.example 2001:4860::1 443)" 'OK|北京|电信|node.example|2001:4860::1|2|2|0.00|10.000'
  assert_equal "$(cut -d'|' -f5 "$R3_CASE_DIR/nping.calls")" $'0\n1\n1'
}
test_ipv6_l2_recovers_error() {
  load_core
  mock_ipv6_route
  R3_NPING_MODE=l2_recovers_error
  assert_equal "$(probe_target cdn6 6 北京 电信 node.example 2001:4860::1 443)" 'OK|北京|电信|node.example|2001:4860::1|1|1|0.00|10.000'
  assert_equal "$(cut -d'|' -f5 "$R3_CASE_DIR/nping.calls")" $'0\n1'
}
test_ipv6_precheck_background_scope() {
  load_core
  mock_ipv6_route
  R3_NPING_MODE=loss
  ipv6_nping_precheck
  assert_equal "$IPV6_NPING_FORCE_L2" 1
  R3_NPING_MODE=success
  test_one cdn6 6 北京 电信 node.example 1 2001:4860::1 443 &
  wait
  assert_equal "$(cut -d'|' -f5 "$R3_CASE_DIR/nping.calls" | tail -1)" 1
  assert_equal "$(cut -d'|' -f6-9 "$RESULT_DIR/cdn6_1")" '1|1|0.00|10.000'
}
test_ipv6_precheck_wrong_ack() {
  load_core
  R3_NPING_MODE=wrong_ack
  ipv6_nping_precheck
  assert_equal "$IPV6_NPING_FORCE_L2" 1
}
test_ipv6_precheck_debug_write_failure() {
  load_core
  DEBUG_MODE=1
  R3_NPING_MODE=wrong_tuple
  mkdir "$RESULT_DIR/nping_mismatch_ipv6_precheck.log"
  ipv6_nping_precheck
  assert_equal "$IPV6_NPING_FORCE_L2" 1
}
test_ipv6_link_local_boundaries() {
  load_core
  local ip
  for ip in fe80::1 FE80::1 fe9f::1 fea0::1 febf::1 fe80:0:0:0:0:0:0:1; do
    if is_valid_ipv6 "$ip"; then fail "link-local address accepted: $ip"; fi
  done
  is_valid_ipv6 2001:4860::1 || fail 'valid public IPv6 rejected'
}

prepare_early_nping() {
  load_core
  R3_NPING_MODE=wrong_ack
  fixture_nping --tcp -p 443 -g 30000 --seq 100 -c 1 8.8.8.8 > "$R3_CASE_DIR/early.raw"
  mkdir "$R3_CASE_DIR/bin"
  cat > "$R3_CASE_DIR/bin/nping" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$R3_CASE_DIR/early.args"
cat "$R3_CASE_DIR/early.raw"
exit "${R3_EARLY_EXIT:-0}"
EOF
  chmod +x "$R3_CASE_DIR/bin/nping"
  unset -f command nping
  PATH="$R3_CASE_DIR/bin:$PATH"
}
test_early_probe_fast_output() {
  prepare_early_nping
  local idx
  for idx in {1..5}; do
    nping_early_probe --tcp -p 443 -g 30000 --seq 100 -c 1 8.8.8.8 > "$R3_CASE_DIR/early.out"
    cmp "$R3_CASE_DIR/early.raw" "$R3_CASE_DIR/early.out" || fail 'coproc lost buffered output'
  done
  assert_equal "$(head -1 "$R3_CASE_DIR/early.args")" -v2
}
test_early_probe_nonzero_exit() {
  prepare_early_nping
  export R3_EARLY_EXIT=7
  local status
  if nping_early_probe --tcp -p 443 -c 1 8.8.8.8 > "$R3_CASE_DIR/early.out"; then
    fail 'nping failure swallowed by coproc'
  else
    status=$?
  fi
  assert_equal "$status" 7
  cmp "$R3_CASE_DIR/early.raw" "$R3_CASE_DIR/early.out" || fail 'failed coproc lost output'
}

run_main_until_worker_check() {
  load_core
  init_privilege() { :; }; require_raw_socket_privilege() { :; }
  clear() { :; }; print_header() { :; }
  check_curl() { :; }; check_nping() { :; }; check_traceroute() { :; }
  check_nexttrace() { return 0; }
  detect_ip_stack() { IPV4_WORK=1; IPV6_WORK=1; }
  start_route_background() { :; }; wait_route_background() { :; }
  resolve_first_public_ipv4() { printf '9.9.9.9\n'; }
  require_remote_nodes() {
    REMOTE_CDN4_NODES=('北京|电信|node.example|8.8.8.8|80' '上海|联通|node.example|1.1.1.1|80')
    REMOTE_CDN6_NODES=('北京|电信|node.example|2001:4860::1|443' '上海|联通|node.example|2606:4700::1111|443')
    REMOTE_CERNET_NODES=('北京|edu.example|101.4.1.1|443' '上海|edu.example|101.4.1.2|443')
    REMOTE_CERNET2_NODES=('北京|edu.example|2001:da8::1|443' '上海|edu.example|2001:da8::2|443')
  }
  # 在真实主流程的 worker 核对处验证计数并结束，后续 CSV 和上传不参与本用例。
  eval "$(declare -f check_worker_results | sed '1s/check_worker_results/check_main_worker_results/')"
  check_worker_results() {
    assert_equal "$1/$2" "$R3_MAIN_EXPECTED/$R3_MAIN_EXPECTED"
    assert_equal "$TOTAL" "$R3_MAIN_TOTAL"
    check_main_worker_results "$@"
    assert_equal "$RESULTS_INCOMPLETE" 0
    exit 0
  }
  PARALLEL=2
  LARGE_PACKET_PRECHECK_PACKETS=4
  INCLUDE_DEFAULT_ROUTE=1
  parse_args --cernet "$@"
  main
  fail 'main did not check workers'
}
test_main_task_counts() {
  R3_MAIN_EXPECTED=10; R3_MAIN_TOTAL=10
  run_main_until_worker_check
}
test_main_filtered_task_counts() {
  R3_MAIN_EXPECTED=5; R3_MAIN_TOTAL=5
  run_main_until_worker_check --province bj
}
test_main_skipped_large_task_counts() {
  R3_PATTERN=precheck_down
  R3_MAIN_EXPECTED=8; R3_MAIN_TOTAL=10
  run_main_until_worker_check
}

test_workers_release_failed_slot() {
  load_core
  PARALLEL=2
  local idx live
  for idx in {1..8}; do
    wait_for_worker_slot 2 0
    live=$(jobs -pr | wc -l | tr -d ' ')
    [ "$live" -lt 2 ] || fail "parallel limit exceeded: $live"
    (
      sleep 0.05
      [ "$idx" -ne 3 ] || exit 17
      printf 'OK|北京|电信|node.example|8.8.8.8|1|1|0.00|10.000\n' > "$RESULT_DIR/cdn4_$idx"
    ) &
  done
  wait_for_workers 0
  assert_equal "$(count_results)" 7
  check_worker_results "$(count_results)" 8 fixture
  assert_equal "$RESULTS_INCOMPLETE" 1
  assert_equal "$(jobs -pr)" ''
}
test_workers_failed_slot_wakes_promptly() {
  load_core
  (
    (sleep 2; : > "$R3_CASE_DIR/release") &
    while [ ! -e "$R3_CASE_DIR/release" ]; do sleep 0.02; done
    wait
  ) &
  (sleep 0.05; exit 127) &
  wait_for_worker_slot 2 0
  [ ! -e "$R3_CASE_DIR/release" ] || fail 'failed worker held a slot until the other worker finished'
  : > "$R3_CASE_DIR/release"
  wait_for_workers 0
  assert_equal "$RESULTS_INCOMPLETE" 1
}
test_workers_empty_result() {
  load_core
  : > "$RESULT_DIR/cdn4_1"
  check_worker_results "$(count_results)" 1 fixture
  assert_equal "$RESULTS_INCOMPLETE" 1
}
test_workers_nonzero_exit() {
  load_core
  (
    printf 'OK|北京|电信|node.example|8.8.8.8|1|1|0.00|10.000\n' > "$RESULT_DIR/cdn4_1"
    sleep 0.2
    exit 17
  ) &
  wait_for_workers 0
  check_worker_results "$(count_results)" 1 fixture
  assert_equal "$RESULTS_INCOMPLETE" 1
}
test_workers_fast_nonzero_exit() {
  load_core
  (
    printf 'OK|北京|电信|node.example|8.8.8.8|1|1|0.00|10.000\n' > "$RESULT_DIR/cdn4_1"
    exit 17
  ) &
  sleep 0.1
  wait_for_workers 0
  check_worker_results "$(count_results)" 1 fixture
  assert_equal "$RESULTS_INCOMPLETE" 1
}
test_workers_multiple_completed_exits() {
  load_core
  # 登记时子进程仍在运行，之后交错完成；Bash 可把旧的 Done 项从 jobs 中移除。
  (sleep 0.05; printf 'OK|北京|电信|node.example|8.8.8.8|1|1|0.00|10.000\n' > "$RESULT_DIR/cdn4_1"; exit 17) &
  wait_for_worker_slot 3 0
  (sleep 0.1; printf 'OK|上海|联通|node.example|1.1.1.1|1|1|0.00|10.000\n' > "$RESULT_DIR/cdn4_2") &
  wait_for_worker_slot 3 0
  sleep 0.2
  wait_for_workers 0
  check_worker_results "$(count_results)" 2 fixture
  assert_equal "$RESULTS_INCOMPLETE" 1
}
test_workers_completed_exit_127() {
  load_core
  (sleep 0.05; printf 'OK|北京|电信|node.example|8.8.8.8|1|1|0.00|10.000\n' > "$RESULT_DIR/cdn4_1"; exit 127) &
  wait_for_worker_slot 3 0
  (sleep 0.1; printf 'OK|上海|联通|node.example|1.1.1.1|1|1|0.00|10.000\n' > "$RESULT_DIR/cdn4_2") &
  wait_for_worker_slot 3 0
  sleep 0.2
  wait_for_workers 0
  check_worker_results "$(count_results)" 2 fixture
  assert_equal "$RESULTS_INCOMPLETE" 1
}
test_workers_exit_127() {
  load_core
  (
    printf 'OK|北京|电信|node.example|8.8.8.8|1|1|0.00|10.000\n' > "$RESULT_DIR/cdn4_1"
    sleep 0.1
    exit 127
  ) &
  wait_for_workers 0
  check_worker_results "$(count_results)" 1 fixture
  assert_equal "$RESULTS_INCOMPLETE" 1
}
test_workers_signal_exit() {
  load_core
  (sleep 0.1; kill -TERM "$BASHPID") &
  wait_for_workers 0
  assert_equal "$RESULTS_INCOMPLETE" 1
}
test_workers_success() {
  load_core
  (sleep 0.05; printf 'OK|北京|电信|node.example|8.8.8.8|1|1|0.00|10.000\n' > "$RESULT_DIR/cdn4_1") &
  wait_for_workers 0
  check_worker_results "$(count_results)" 1 fixture
  assert_equal "$RESULTS_INCOMPLETE" 0
}
test_workers_missing_outfile() {
  load_core
  mkdir "$RESULT_DIR/cdn4_1"
  test_one cdn4 4 北京 电信 node.example 1 8.8.8.8 80 &
  wait_for_workers 0
  check_worker_results "$(count_results)" 1 fixture
  assert_equal "$RESULTS_INCOMPLETE" 1
}

assert_route_background_status() {
  local worker_rc="$1" expected="$2"
  load_core
  ROUTE_PROGRESS_TOTAL=1
  MULTI_PROGRESS_MODE=1
  PARALLEL=1
  print_cdn_entries() { printf '北京|电信|fixture.example|8.8.8.8|443\n'; }
  route_trace_one() {
    printf 'OK|北京|电信|tcp|fixture.example|Hidden\n' > "$RESULT_DIR/${9}_${6}"
    return "$worker_rc"
  }
  start_route_background "$R3_CASE_DIR/routes" '' 1 0
  wait_route_background > "$R3_CASE_DIR/wait.log" 2>&1
  assert_equal "$(count_route_progress)" 1
  assert_equal "$RESULTS_INCOMPLETE" "$expected"
  [ -s "$R3_CASE_DIR/routes" ] || fail 'route background lost partial labels'
  [ -s "$RESULT_DIR/summary_route4_1" ] || fail 'route background removed worker output'
  if [ "$worker_rc" -ne 0 ]; then
    grep -q '回程识别后台任务异常退出' "$R3_CASE_DIR/wait.log" || fail 'route background failure not reported'
    grep -q '状态 17' "$RESULT_DIR/route.log" || fail 'worker failure not captured'
  fi
}
test_route_background_propagates_internal_worker_failure() { assert_route_background_status 17 1; }
test_route_background_success() { assert_route_background_status 0 0; }

assert_speedtest_background_status() {
  local worker_rc="$1" expected="$2"
  load_core
  MULTI_PROGRESS_MODE=1
  SPEEDTEST_PROGRESS_TOTAL=1
  speedtest_applecdn6_tests_enabled() { return 1; }
  collect_speedtest_results() {
    printf 'ROW\tpartial;1|2|3|node|city\n' > "$SPEEDTEST_STATE_FILE"
    return "$worker_rc"
  }
  start_speedtest_background 0 0
  wait_speedtest_background > "$R3_CASE_DIR/wait.log" 2>&1
  assert_equal "$RESULTS_INCOMPLETE" "$expected"
  assert_equal "${SPEEDTEST_ROWS[*]}" 'partial;1|2|3|node|city'
  if [ "$worker_rc" -ne 0 ]; then
    grep -q '测速后台任务异常退出' "$R3_CASE_DIR/wait.log" || fail 'speedtest background failure not reported'
    grep -q '17' "$R3_CASE_DIR/wait.log" || fail 'speedtest failure status not reported'
  fi
}
test_speedtest_background_propagates_failure() { assert_speedtest_background_status 17 1; }
test_speedtest_background_success() { assert_speedtest_background_status 0 0; }

if [ "${1:-}" = --case ]; then
  "$2"
  exit 0
fi

RUN_ROOT=${R3_TEST_RUN_ROOT:-$REPO_ROOT/artifacts/tmp/test-runs}
mkdir -p "$RUN_ROOT"
RUN_DIR=$(mktemp -d "$RUN_ROOT/probes-and-workers.XXXXXX")
export R3_REPO_ROOT="$REPO_ROOT"
tests=(
  test_size_cdn4 test_size_cdn6 test_size_cernet test_size_cernet2
  test_size_zero test_size_below_header test_size_maximum test_default_size
  test_probe_count_and_rtt test_probe_loss test_probe_wrong_tuple test_probe_wrong_ack
  test_probe_payload_ack test_probe_nonzero_exit test_probe_malformed_time
  test_probe_missing_nping test_probe_invalid_ports test_probe_missing_ip
  test_combine_weighted_rtt test_backup_combined_result
  test_backup_replaces_failed_primary test_backup_failure_preserves_primary test_debug_write_failure
  test_large_precheck_scope test_large_precheck_failure test_large_precheck_dns_failure test_large_background_scope
  test_ipv6_l2_retry test_ipv6_l2_recovers_error test_ipv6_precheck_background_scope test_ipv6_precheck_wrong_ack
  test_ipv6_precheck_debug_write_failure test_ipv6_link_local_boundaries
  test_early_probe_fast_output test_early_probe_nonzero_exit
  test_main_task_counts test_main_filtered_task_counts test_main_skipped_large_task_counts
  test_workers_release_failed_slot test_workers_failed_slot_wakes_promptly test_workers_empty_result
  test_workers_nonzero_exit test_workers_fast_nonzero_exit test_workers_multiple_completed_exits
  test_workers_completed_exit_127 test_workers_exit_127
  test_workers_signal_exit test_workers_success test_workers_missing_outfile
  test_route_background_propagates_internal_worker_failure test_route_background_success
  test_speedtest_background_propagates_failure test_speedtest_background_success
)
if [ "$#" -gt 0 ]; then tests=("$@"); fi
passed=0; failed=0
for test_name in "${tests[@]}"; do
  export R3_CASE_DIR="$RUN_DIR/$test_name"
  export TMPDIR="$R3_CASE_DIR/tmp"
  mkdir -p "$TMPDIR"
  if timeout 45 env -i PATH="$PATH" HOME="${HOME:-}" TMPDIR="$TMPDIR" \
    R3_CASE_DIR="$R3_CASE_DIR" R3_REPO_ROOT="$REPO_ROOT" R3_CORE_SOURCE="$CORE_SOURCE" \
    LANG="${LANG:-}" LC_ALL="${LC_ALL:-}" SYSTEMROOT="${SYSTEMROOT:-}" WINDIR="${WINDIR:-}" \
    bash "$0" --case "$test_name" > "$R3_CASE_DIR/output.log" 2>&1; then
    printf 'PASS %s\n' "$test_name"
    passed=$((passed + 1))
  else
    status=$?
    printf 'FAIL %s (exit %s)\n' "$test_name" "$status"
    cat "$R3_CASE_DIR/output.log"
    failed=$((failed + 1))
  fi
done
printf '\n%s passed; %s failed\nArtifacts: %s\n' "$passed" "$failed" "$RUN_DIR"
[ "$failed" -eq 0 ]
