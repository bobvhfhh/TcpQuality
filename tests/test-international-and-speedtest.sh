#!/usr/bin/env bash
# 国际互联与单线程测速回归；网络、iPerf3、ss 和计数器均由本地桩接管。
set -euo pipefail

REPO_ROOT=${R4_REPO_ROOT:-$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}
CORE_SOURCE=${R4_CORE_SOURCE:-$REPO_ROOT/runTcpQuality-core.sh}

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_equal() { [ "$1" = "$2" ] || fail "expected <$2>, got <$1>"; }

load_core() {
  source <(sed '/^bootstrap_nixos_environment /d; /^parse_args /,$d' "$CORE_SOURCE")
  trap - EXIT
  curl() { fail 'unexpected network request'; }
  resolve_first_public_ipv4() { printf '8.8.8.8'; }
  resolve_first_public_ipv6() { printf '2001:4860::1'; }
  # 保留本套件的中间文件，便于逐项核对输入、输出与失败原因。
  rm() { :; }
}

mock_nodes() {
  curl() { cat "$R4_CASE_DIR/nodes.tsv"; }
}

test_tos_unterminated_row() {
  load_core; mock_nodes
  printf 'tos\t4\t上海\t电信\tnode.example\t8.8.8.8\t443\tcn-shanghai' > "$R4_CASE_DIR/nodes.tsv"
  load_remote_speedtest_nodes || fail 'TOS final row without newline was lost'
  assert_equal "$(speedtest_pick_candidate 电信 cn-shanghai)" '8.8.8.8|上海|cn-shanghai'
}

test_tos_crlf() {
  load_core; mock_nodes
  printf 'tos\t4\t北京\t电信\tnode.example\t8.8.8.8\r\n' > "$R4_CASE_DIR/nodes.tsv"
  load_remote_speedtest_nodes
  assert_equal "$(speedtest_pick_candidate 电信 cn-beijing)" '8.8.8.8|北京|cn-beijing'
}

assert_tos_rejected() {
  load_core; mock_nodes
  local original=$SPEEDTEST_TOS_CT_CANDIDATES
  printf 'tos\t4\t北京\t电信\tnode.example\t%s\t443\tcn-beijing\n' "$1" > "$R4_CASE_DIR/nodes.tsv"
  if load_remote_speedtest_nodes; then fail "invalid TOS address accepted: $1"; fi
  assert_equal "$SPEEDTEST_TOS_REMOTE_LOADED" 0
  assert_equal "$SPEEDTEST_TOS_CT_CANDIDATES" "$original"
}
test_tos_invalid_ipv4() { assert_tos_rejected 999.1.1.1; }
test_tos_private_ipv4() { assert_tos_rejected 10.0.0.1; }
test_tos_loopback_ipv4() { assert_tos_rejected 127.0.0.1; }
test_tos_cgnat_ipv4() { assert_tos_rejected 100.64.0.1; }
test_tos_link_local_ipv4() { assert_tos_rejected 169.254.1.1; }
test_tos_wrong_family() { assert_tos_rejected 2001:4860::1; }

test_tos_mixed_nodes() {
  load_core; mock_nodes
  printf '%s\n' \
    $'tos\t4\t北京\t电信\tnode.example\t10.0.0.1\t443\tcn-beijing' \
    $'tos\t4\t上海\t电信\tnode.example\t8.8.8.8\t443\tcn-shanghai' \
    $'tos\t4\t广东\t联通\tnode.example\t1.1.1.1\t443\tcn-guangzhou' > "$R4_CASE_DIR/nodes.tsv"
  load_remote_speedtest_nodes
  assert_equal "$(speedtest_pick_candidate 电信 cn-beijing)" ''
  assert_equal "$(speedtest_pick_candidate 电信 cn-shanghai)" '8.8.8.8|上海|cn-shanghai'
  assert_equal "$(speedtest_pick_candidate 联通 cn-guangzhou)" '1.1.1.1|广东|cn-guangzhou'
}

test_apple6_unterminated_row() {
  load_core; mock_nodes
  printf 'applecdn\t6\t深圳\t移动\tnode.example\t2001:4860::1\t443' > "$R4_CASE_DIR/nodes.tsv"
  load_remote_applecdn6_nodes || fail 'Apple IPv6 final row without newline was lost'
  assert_equal "${SPEEDTEST_APPLECDN6_NODES[*]}" '深圳移动|2001:4860::1'
}

test_apple6_crlf() {
  load_core; mock_nodes
  printf 'applecdn\t6\t重庆\t移动\tnode.example\t2001:4860::1\r\n' > "$R4_CASE_DIR/nodes.tsv"
  load_remote_applecdn6_nodes || fail 'Apple IPv6 CRLF row was lost'
  assert_equal "${SPEEDTEST_APPLECDN6_NODES[*]}" '重庆移动|2001:4860::1'
}

test_apple6_nonpublic_addresses() {
  load_core; mock_nodes
  local ip
  for ip in :: ::1 fc00::1 fd00::1 fe80::1 febf::1 ff02::1 2002::1 8.8.8.8 '2001::4860::1'; do
    printf 'applecdn\t6\t深圳\t移动\tnode.example\t%s\t443\n' "$ip"
  done > "$R4_CASE_DIR/nodes.tsv"
  if load_remote_applecdn6_nodes; then fail 'nonpublic or malformed Apple IPv6 address accepted'; fi
  assert_equal "${#SPEEDTEST_APPLECDN6_NODES[@]}" 0
}

setup_iperf() {
  load_core
  INTERNATIONAL_IPERF_MAX_ATTEMPTS=1
  INTERNATIONAL_IPERF_BUDGET_SECONDS=45
  DEBUG_MODE=1
  R4_HAS_TIMEOUT=1
  R4_HAS_SS=0
  R4_IPERF_RC=0
  R4_IPERF_MODE=success
  R4_EXHAUST_CLOCK=0
  command() {
    case "${1:-}:${2:-}" in
      -v:timeout) [ "$R4_HAS_TIMEOUT" -eq 1 ]; return ;;
      -v:ss) [ "$R4_HAS_SS" -eq 1 ]; return ;;
    esac
    builtin command "$@"
  }
  timeout() {
    [ "$1:$2" = -k:1 ] || fail 'unexpected timeout arguments'
    printf '%s\n' "$3" >> "$R4_CASE_DIR/timeouts"
    shift 3
    if [ "$R4_EXHAUST_CLOCK" -eq 1 ]; then SECONDS=10000; fi
    "$@"
  }
  iperf3() {
    local family=4 direction=upload ip= port= call
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -4|-6) family=${1#-}; shift ;;
        -R) direction=download; shift ;;
        -c) ip=$2; shift 2 ;;
        -p) port=$2; shift 2 ;;
        -t|-b|--connect-timeout) shift 2 ;;
        -J) shift ;;
        *) fail "unexpected iperf argument: $1" ;;
      esac
    done
    printf '%s|%s|%s|%s\n' "$family" "$direction" "$ip" "$port" >> "$R4_CASE_DIR/iperf.calls"
    call=$(wc -l < "$R4_CASE_DIR/iperf.calls" | tr -d ' ')
    case "$R4_IPERF_MODE" in
      busy) printf '{"error":"the server is busy running a test"}\n' ;;
      refused) printf '{"error":"Connection refused"}\n' ;;
      unreachable) printf '{"error":"Network is unreachable"}\n' ;;
      retry) if [ "$call" -lt 3 ]; then printf '{"error":"the server is busy running a test"}\n'; return 1; fi ;;&
      success|retry)
        printf '{"start":{"connected":[{"socket":5,"local_host":"1.0.0.1","local_port":40000,"remote_host":"%s","remote_port":%s}],"test_start":{"protocol":"TCP","num_streams":1,"duration":5}},"intervals":[{"streams":[{"rtt":25000}]}],"end":{"streams":[{"sender":{"socket":5,"seconds":5,"bytes":625000,"bits_per_second":1000000,"retransmits":3,"mean_rtt":25000},"receiver":{"socket":5,"seconds":5,"bytes":625000,"bits_per_second":1000000}}],"sum_sent":{"seconds":5,"bytes":625000,"retransmits":3},"sum_received":{"seconds":5,"bytes":625000}}}\n' "$ip" "$port"
        ;;
    esac
    if [ "${R4_RECOVER_AFTER_TIMEOUT:-0}" -eq 1 ] && [ "$call" -gt 1 ]; then return 0; fi
    return "$R4_IPERF_RC"
  }
  # 仅替代本机缺失的 jq 边界；读取 iPerf 桩实际写出的完整 JSON。
  jq() {
    local mode=$1 filter=$2 json
    json=$(cat "$3")
    case "$filter" in
      *mean_rtt*) printf '%s\n' "$json" | sed -nE 's/.*"mean_rtt":([0-9]+).*/\1/p' ;;
      *sender.retransmits*) printf '%s\n' "$json" | sed -nE 's/.*"retransmits":([0-9]+).*/\1/p' ;;
      '.error // empty') printf '%s\n' "$json" | sed -nE 's/.*"error":"([^"]*)".*/\1/p' ;;
      *)
        [ "$mode" = -e ] || fail "unexpected jq query: $filter"
        [[ "$json" != *'"error":'* && "$json" == *'"connected":[{'* ]]
        ;;
    esac
  }
  ss() { printf 'ESTAB 0 0 1.0.0.1:40000 8.8.8.8:5201\n  cubic rtt:17.5/1 bytes_received:625000\n'; }
}

run_iperf() { international_latency_test_one 1 "${1:-4}" "${2:-upload}" asia 亚洲 fixture 8.8.8.8 5201; }
assert_iperf_failure() {
  local rc=$1 direction=$2 has_timeout=$3
  setup_iperf
  R4_IPERF_RC=$rc
  R4_HAS_TIMEOUT=$has_timeout
  [ "$direction" != download ] || R4_HAS_SS=1
  run_iperf 4 "$direction"
  assert_equal "$(cut -d'|' -f1 "$RESULT_DIR/international_latency_4_${direction}_1")" FAIL
}
test_iperf_timeout_upload() { assert_iperf_failure 124 upload 1; }
test_iperf_killed_upload() { assert_iperf_failure 137 upload 1; }
test_iperf_timeout_download() { assert_iperf_failure 124 download 1; }
test_iperf_killed_download() { assert_iperf_failure 137 download 1; }
test_iperf_direct_timeout_upload() { assert_iperf_failure 124 upload 0; }
test_iperf_direct_killed_upload() { assert_iperf_failure 137 upload 0; }
test_iperf_wait_timeout_download() { assert_iperf_failure 124 download 0; }
test_iperf_wait_killed_download() { assert_iperf_failure 137 download 0; }

test_iperf_success() {
  setup_iperf
  run_iperf
  assert_equal "$(cat "$RESULT_DIR/international_latency_4_upload_1")" 'OK|4|upload|asia|亚洲|fixture|8.8.8.8|8.8.8.8|25.000|3'
}
test_iperf_reverse_tcp_info() {
  setup_iperf; R4_HAS_SS=1
  run_iperf 4 download
  assert_equal "$(cut -d'|' -f1-2 "$R4_CASE_DIR/iperf.calls")" '4|download'
  assert_equal "$(cut -d'|' -f1 "$RESULT_DIR/international_latency_4_download_1")" OK
}
test_iperf_reverse_retains_latest_tcp_info_sample() {
  setup_iperf
  R4_HAS_SS=1
  eval "$(declare -f iperf3 | sed '1s/iperf3/fixture_iperf3/')"
  iperf3() {
    fixture_iperf3 "$@" | sed 's/"mean_rtt":25000/"mean_rtt":0/g; s/"rtt":25000/"rtt":0/g'
    local attempt
    for attempt in {1..100}; do
      [ ! -e "$R4_CASE_DIR/ss.finished" ] || return 0
      sleep 0.02
    done
    return 1
  }
  ss() {
    local count=0 rtt
    [ ! -f "$R4_CASE_DIR/ss.calls" ] || read -r count < "$R4_CASE_DIR/ss.calls"
    count=$((count + 1))
    printf '%s\n' "$count" > "$R4_CASE_DIR/ss.calls"
    case "$count" in
      1) rtt=17.5 ;;
      2) rtt=19.5 ;;
      *) : > "$R4_CASE_DIR/ss.finished"; return 0 ;;
    esac
    printf 'ESTAB 0 0 1.0.0.1:40000 8.8.8.8:5201\n cubic rtt:%s/1 bytes_received:625000\n' "$rtt"
  }
  run_iperf 4 download
  [ "$(cat "$R4_CASE_DIR/ss.calls")" -ge 3 ] || fail 'fixture did not close the sampled connection'
  assert_equal "$(cut -d'|' -f1 "$RESULT_DIR/international_latency_4_download_1")" OK
  assert_equal "$(cut -d'|' -f9 "$RESULT_DIR/international_latency_4_download_1")" 19.500
}
test_iperf_nonzero_exit_upload() { assert_iperf_failure 17 upload 1; }
test_iperf_nonzero_exit_download() { assert_iperf_failure 17 download 1; }
test_iperf_signal_exit_upload() { assert_iperf_failure 143 upload 0; }
test_iperf_signal_exit_download() { assert_iperf_failure 143 download 0; }
test_iperf_ipv6_ports() {
  setup_iperf
  run_iperf 6 download
  assert_equal "$(cat "$R4_CASE_DIR/iperf.calls")" '6|download|2001:4860::1|5206'
}
test_iperf_stops_on_success() {
  setup_iperf; INTERNATIONAL_IPERF_MAX_ATTEMPTS=10; R4_IPERF_MODE=retry
  run_iperf
  assert_equal "$(cut -d'|' -f4 "$R4_CASE_DIR/iperf.calls" | paste -sd, -)" '5201,5202,5203'
  assert_equal "$(cut -d'|' -f1 "$RESULT_DIR/international_latency_4_upload_1")" OK
}
test_iperf_retries_after_timeout() {
  setup_iperf; INTERNATIONAL_IPERF_MAX_ATTEMPTS=10; R4_IPERF_RC=124; R4_RECOVER_AFTER_TIMEOUT=1
  run_iperf
  assert_equal "$(wc -l < "$R4_CASE_DIR/iperf.calls" | tr -d ' ')" 2
  assert_equal "$(cut -d'|' -f1 "$RESULT_DIR/international_latency_4_upload_1")" OK
}
test_iperf_primary_fallback_limits() {
  setup_iperf; INTERNATIONAL_IPERF_MAX_ATTEMPTS=10; R4_IPERF_MODE=busy
  international_latency_test_one 1 4 upload asia 亚洲 fixture 8.8.8.8 5201 '' 1.1.1.1 5201
  assert_equal "$(awk -F'|' '$3=="8.8.8.8"{n++} END{print n+0}' "$R4_CASE_DIR/iperf.calls")" 10
  assert_equal "$(awk -F'|' '$3=="1.1.1.1"{n++} END{print n+0}' "$R4_CASE_DIR/iperf.calls")" 10
  assert_equal "$(cut -d'|' -f4 "$R4_CASE_DIR/iperf.calls" | head -10 | paste -sd, -)" '5201,5202,5203,5204,5205,5201,5202,5203,5204,5205'
}
test_iperf_refusal_limit() {
  setup_iperf; INTERNATIONAL_IPERF_MAX_ATTEMPTS=10; R4_IPERF_MODE=refused
  run_iperf
  assert_equal "$(wc -l < "$R4_CASE_DIR/iperf.calls" | tr -d ' ')" 5
}
test_iperf_unreachable_stops() {
  setup_iperf; INTERNATIONAL_IPERF_MAX_ATTEMPTS=10; R4_IPERF_MODE=unreachable
  run_iperf
  assert_equal "$(wc -l < "$R4_CASE_DIR/iperf.calls" | tr -d ' ')" 1
}
test_iperf_shared_deadline() {
  setup_iperf; INTERNATIONAL_IPERF_MAX_ATTEMPTS=10; R4_IPERF_MODE=busy; R4_EXHAUST_CLOCK=1
  international_latency_test_one 1 4 upload asia 亚洲 fixture 8.8.8.8 5201 '' 1.1.1.1 5201
  assert_equal "$(wc -l < "$R4_CASE_DIR/iperf.calls" | tr -d ' ')" 1
  assert_equal "$(cut -d'|' -f7 "$RESULT_DIR/international_latency_4_upload_1")" 8.8.8.8
}
test_iperf_remaining_timeout() {
  setup_iperf
  international_latency_test_one 1 4 upload asia 亚洲 fixture 8.8.8.8 5201 '' '' '' '' '' "$((SECONDS + 2))"
  local duration
  duration=$(cat "$R4_CASE_DIR/timeouts")
  [ "$duration" -ge 1 ] && [ "$duration" -le 2 ] || fail "timeout exceeded remaining budget: $duration"
}

setup_apple() {
  load_core
  SPEEDTEST_TOS_TIMEOUT=10
  SPEEDTEST_APPLECDN_MAX_MB=1
  R4_CURL_RC=0
  R4_HTTP=200
  R4_BYTES=1000000
  R4_TOTAL=1.000
  R4_CURL_SPEED=1000000
  speedtest_tcp_info_monitor_start() { return 1; }
  speedtest_counter_stop_current() { :; }
  dd() { :; }
  curl() {
    printf '%s\n' "$*" >> "$R4_CASE_DIR/curl.args"
    printf '%s|%s|%s|8.8.8.8|0.010|0.020|0.030|%s' "$R4_BYTES" "$R4_TOTAL" "$R4_CURL_SPEED" "$R4_HTTP"
    return "$R4_CURL_RC"
  }
}
run_apple() { "speedtest_applecdn_curl_$1" "$R4_CASE_DIR/apple-$1" -4 8.8.8.8 "${2:-0}"; }
assert_apple() { local result; result=$(run_apple "$1" "${3:-0}"); assert_equal "${result%%|*}" "$2"; }
test_apple_download_http500() { setup_apple; R4_HTTP=500; assert_apple download failed; }
test_apple_upload_http500() { setup_apple; R4_HTTP=500; assert_apple upload failed; }
test_apple_download_reset() { setup_apple; R4_CURL_RC=56; assert_apple download failed; }
test_apple_upload_reset() { setup_apple; R4_CURL_RC=56; assert_apple upload failed; }
test_apple_download_ok() { setup_apple; assert_apple download 8.0; }
test_apple_upload_ok() { setup_apple; assert_apple upload 8.0; }
test_apple_download_timed_prefix() { setup_apple; R4_CURL_RC=28; R4_TOTAL=10.000; assert_apple download 0.8; }
test_apple_upload_timed_prefix() { setup_apple; R4_CURL_RC=28; R4_TOTAL=10.000; assert_apple upload 0.8; }
test_apple_download_early_timeout() { setup_apple; R4_CURL_RC=28; assert_apple download failed; }
test_apple_upload_early_timeout() { setup_apple; R4_CURL_RC=28; assert_apple upload failed; }
test_apple_download_timeout_http500() { setup_apple; R4_CURL_RC=28; R4_TOTAL=10.000; R4_HTTP=500; assert_apple download failed; }
test_apple_upload_timeout_http500() { setup_apple; R4_CURL_RC=28; R4_TOTAL=10.000; R4_HTTP=500; assert_apple upload failed; }
test_apple_download_empty_timeout() { setup_apple; R4_CURL_RC=28; R4_TOTAL=10.000; R4_BYTES=0; R4_CURL_SPEED=0; assert_apple download failed; }
test_apple_upload_empty_timeout() { setup_apple; R4_CURL_RC=28; R4_TOTAL=10.000; R4_BYTES=0; R4_CURL_SPEED=0; assert_apple upload failed; }
test_apple_strict_download_ok() { setup_apple; assert_apple download 8.0 1; }
test_apple_strict_upload_ok() { setup_apple; assert_apple upload 8.0 1; }
test_apple_strict_download_timed_prefix() { setup_apple; R4_CURL_RC=28; R4_TOTAL=10.000; assert_apple download 0.8 1; }
test_apple_strict_upload_timed_prefix() { setup_apple; R4_CURL_RC=28; R4_TOTAL=10.000; assert_apple upload 0.8 1; }
test_apple_strict_upload_413() { setup_apple; R4_HTTP=413; assert_apple upload 8.0 1; }
test_apple_regular_upload_413() { setup_apple; R4_HTTP=413; assert_apple upload failed; }
test_apple_upload_producer_sigpipe() { setup_apple; dd() { return 141; }; assert_apple upload 8.0; }
test_apple_strict_upload_producer_sigpipe() { setup_apple; dd() { return 141; }; assert_apple upload 8.0 1; }

test_apple_failure_csv_and_display() {
  setup_apple; R4_HTTP=500
  ONLY_IPV4=1; ONLY_IPV6=0
  speedtest_ipv4_available() { return 0; }
  speedtest_collect_applecdn
  speedtest_append_tcp_config_csv() { :; }
  append_speedtest_csv "$R4_CASE_DIR/report.csv"
  assert_equal "$(cut -d, -f7-10 "$R4_CASE_DIR/report.csv")" 'FAIL,failed,failed,failed'
  show_speedtest_results > "$R4_CASE_DIR/display.txt"
  grep -q failed "$R4_CASE_DIR/display.txt" || fail 'failed Apple directions absent from display'
}

test_http_probe_headers() {
  load_core
  curl() {
    printf '%s\n' "$*" > "$R4_CASE_DIR/curl.args"
    printf 'HTTP/2 200\r\ncf-ray: abc-HKG\r\ncf-cache-status: HIT\r\n\r\n'
  }
  assert_equal "$(international_http_probe fixture.example 8.8.8.8 /test)" '200|CF:HKG|HIT'
  [[ "$(cat "$R4_CASE_DIR/curl.args")" == *'--resolve fixture.example:443:8.8.8.8'* ]] || fail 'HTTP endpoint was not pinned'
}
test_http_probe_optional() { load_core; assert_equal "$(international_http_probe fixture.example 8.8.8.8)" '-|-|-'; }
test_international_weighted_results() {
  load_core
  resolve_public_ipv4s() { printf '8.8.8.8\n1.1.1.1\n'; }
  probe_target() {
    if [ "$6" = 8.8.8.8 ]; then printf 'OK|site|网站|fixture.example|8.8.8.8|3|2|33.33|10.000';
    else printf 'OK|site|网站|fixture.example|1.1.1.1|3|1|66.67|40.000'; fi
  }
  international_test_one 1 网站 site Website fixture.example
  assert_equal "$(cat "$RESULT_DIR/internet_1")" 'OK|网站|site|fixture.example|8.8.8.8|6|3|50.00|20.000'
}
test_telegram_csv_family() {
  load_core
  probe_target() { printf 'OK|Telegram DC1|网站|2001:4860::1|2001:4860::1|15|15|0.00|20.000'; }
  international_telegram_dc_test_one 1 6 1 2001:4860::1 443
  international_task_count() { printf 1; }
  append_international_csv "$R4_CASE_DIR/report.csv"
  assert_equal "$(cat "$R4_CASE_DIR/report.csv")" '国际互联,IPv6,Telegram DC1-IPv6,网站,2001:4860::1,2001:4860::1,OK,15,15,0.00,20.000,TCP443'
}
test_iperf_csv_fields() {
  setup_iperf; run_iperf
  INTERNATIONAL_IPERF_TARGETS=('asia|亚洲|fixture|8.8.8.8|5201')
  international_latency_families() { printf '4\n'; }
  append_international_latency_csv "$R4_CASE_DIR/report.csv"
  assert_equal "$(cat "$R4_CASE_DIR/report.csv")" '国际互联,IPv4,fixture,延迟,8.8.8.8,8.8.8.8,OK,0,0,0.00,25.000,iPerf3,亚洲,asia,,,3,upload'
}
test_speedtest_csv_partial_failure() {
  load_core
  SPEEDTEST_ROWS=('AppleCDN;failed|-|8.0|fixture.example|Apple IPv4|10|20|30|40;')
  speedtest_append_tcp_config_csv() { :; }
  append_speedtest_csv "$R4_CASE_DIR/report.csv"
  assert_equal "$(cat "$R4_CASE_DIR/report.csv")" '三网单线程速度,AppleCDN,Apple IPv4,Apple IPv4,,,FAIL,failed,-,8.0,,,10,20,30,40'
}

setup_rank_counter_case() {
  load_core
  # core 运行时未启用 nounset；保留相同选项以执行完整 probe 输出路径。
  set +u
  SPEEDTEST_DOMESTIC_ONLY=0
  SPEEDTEST_RANK_ELIGIBLE=1
  SPEEDTEST_RANK_DISABLED_REASON=''
  SPEEDTEST_STATE_FILE="$RESULT_DIR/speedtest.state"
  RANK_SESSION_API=https://rank.example/session
  SPEEDTEST_TOS_TIMEOUT=1
  SPEEDTEST_TOS_NETWORK=public
  DEBUG_MODE=0
  uname() { printf 'Linux\n'; }
  require_raw_socket_privilege() { :; }
  check_curl() { :; }
  speedtest_dependencies_ready() { return 0; }
  load_remote_speedtest_nodes() { return 0; }
  ensure_public_ips_for_rank() { :; }
  install_speedtest_counter_dependency() { :; }
  iptables() { :; }
  ip() { printf 'default via 1.0.0.1 dev fixture\n'; }
  request_rank_session() {
    RANK_SESSION_ID=session-test
    RANK_SESSION_TOKEN=rank-test-token
    RANK_SESSION_STARTED_AT=start
    RANK_SESSION_EXPIRES_AT=expires
    RANK_SESSION_IP4=1.0.0.1
  }
  speedtest_applecdn_tests_enabled() { return 1; }
  speedtest_applecdn6_tests_enabled() { return 1; }
  speedtest_ipv4_selected() { return 0; }
  speedtest_group_count() { printf 1; }
  speedtest_group_specs() { printf 'IPv4|cn-beijing|1\n'; }
  speedtest_pick_candidate() { printf '8.8.8.8|北京|cn-beijing'; }
  speedtest_show_progress() { :; }
  speedtest_cleanup() { :; }
  speedtest_tos_bucket_host() { printf 'bucket.example'; }
  speedtest_tos_object_size_bytes() { printf 1000; }
  speedtest_tos_upload_key() { printf 'test-key'; }
  speedtest_tos_delete_object() { :; }
  speedtest_zero_stream() { :; }
  speedtest_counter_start() {
    local probe=0
    [ ! -f "$R4_CASE_DIR/counter.calls" ] || read -r probe < "$R4_CASE_DIR/counter.calls"
    probe=$((probe + 1))
    printf '%s\n' "$probe" > "$R4_CASE_DIR/counter.calls"
    printf '%s|%s|%s\n' "$probe" "$SPEEDTEST_RANK_ELIGIBLE" "$SPEEDTEST_RANK_DISABLED_REASON" >> "$R4_CASE_DIR/counter.parentstate"
    printf '0\n' > "$R4_CASE_DIR/counter.phase"
    [ "$R7_COUNTER_MODE:$probe" != unavailable:1 ]
  }
  speedtest_counter_bytes() {
    local probe phase
    read -r probe < "$R4_CASE_DIR/counter.calls"
    read -r phase < "$R4_CASE_DIR/counter.phase"
    printf '%s\n' "$((phase + 1))" > "$R4_CASE_DIR/counter.phase"
    case "$R7_COUNTER_MODE:$probe:$phase" in
      read_failed:1:1) printf -- '-' ;;
      zero:1:*) printf 100 ;;
      *) printf '%s' "$((100 + phase * 1000))" ;;
    esac
  }
  speedtest_counter_packets() { printf 10; }
  speedtest_counter_stop_current() { :; }
  speedtest_net_bytes() { printf 100; }
  speedtest_retrans_count() { printf 0; }
  speedtest_tcp_info_monitor_start() { return 1; }
  speedtest_tcp_info_monitor_stop() { :; }
  speedtest_retrans_trace_start() { return 1; }
  speedtest_retrans_trace_stop() { :; }
  speedtest_write_probe_meta() { :; }
  curl() { printf '200|1000|1000|1000|1000|0.001|0.002|0.003|0.004|0.005|0.100|8.8.8.8'; }
}

assert_rank_counter_result() {
  R7_COUNTER_MODE="$1"
  local expected="$2" reason="$3" rank
  setup_rank_counter_case
  collect_speedtest_results > "$R4_CASE_DIR/collect.log" 2>&1
  assert_equal "$SPEEDTEST_RANK_ELIGIBLE" "$expected"
  assert_equal "$SPEEDTEST_RANK_DISABLED_REASON" "$reason"
  assert_equal "$(cat "$R4_CASE_DIR/counter.calls")" 6
  assert_equal "$(sed -n '2p' "$R4_CASE_DIR/counter.parentstate")" "2|$expected|$reason"
  rank=$(sed -n 's/^RANK\t//p' "$SPEEDTEST_STATE_FILE")
  assert_equal "$(printf '%s' "$rank" | cut -d'|' -f6)" "$expected"
  assert_equal "$(printf '%s' "$rank" | cut -d'|' -f7)" "$reason"
  if [ "$expected" -eq 0 ]; then
    assert_equal "$RANK_SESSION_ID/$RANK_SESSION_TOKEN/$RANK_SESSION_STARTED_AT/$RANK_SESSION_EXPIRES_AT/$RANK_SESSION_IP4" '////'
    assert_equal "$(printf '%s' "$rank" | cut -d'|' -f1-5)" '||||'
  else
    assert_equal "$RANK_SESSION_TOKEN" rank-test-token
    assert_equal "$(printf '%s' "$rank" | cut -d'|' -f2)" rank-test-token
  fi
}
test_rank_counter_start_failure_survives_subshell() { assert_rank_counter_result unavailable 0 target_counter_unavailable; }
test_rank_counter_read_failure_survives_subshell() { assert_rank_counter_result read_failed 0 target_counter_read_failed; }
test_rank_counter_zero_survives_subshell() { assert_rank_counter_result zero 0 target_counter_zero; }
test_rank_counter_success_keeps_credentials() { assert_rank_counter_result success 1 ''; }

test_rank_invalid_probe_returns_existing_status() {
  setup_rank_counter_case
  SPEEDTEST_TOS_NETWORK=private
  SPEEDTEST_RANK_ELIGIBLE=0
  SPEEDTEST_RANK_DISABLED_REASON=already_disabled
  local result
  result=$(speedtest_run_probe download "$R4_CASE_DIR/probe" 8.8.8.8)
  assert_equal "$result" 'failed|0|-1|-1|0|already_disabled'
  [ ! -e "$R4_CASE_DIR/counter.calls" ] || fail 'invalid probe started target counter'
}

setup_ss_fixture() {
  load_core
  ss() { cat "$R4_CASE_DIR/ss.out"; }
}

test_ss_rtt_exact_remote_ipv4() {
  setup_ss_fixture
  cat > "$R4_CASE_DIR/ss.out" <<'EOF'
ESTAB 0 0 1.0.0.1:40000 18.8.8.8:5201
 cubic rtt:999.125/1 bytes_received:1000
ESTAB 0 0 8.8.8.8:5201 9.9.9.9:5201
 cubic rtt:888.125/1 bytes_received:1000
ESTAB 0 0 1.0.0.1:40000 8.8.8.8:52010
 cubic rtt:777.125/1 bytes_received:1000
ESTAB 0 0 1.0.0.1:40000 8.8.8.8:5201
 cubic rtt:25.125/1 bytes_received:1000
ESTAB 0 0 1.0.0.1:40000 18.8.8.8:5201
 cubic rtt:666.125/1 bytes_received:1000
EOF
  assert_equal "$(tcp_info_rtt_ms 8.8.8.8 5201)" 25.125
}

test_ss_rtt_normalizes_ipv6_without_state() {
  setup_ss_fixture
  printf '0 0 [2001:4860::2]:40000 [2606:4700:4700::1111]:5201\n cubic rtt:26.125/1 bytes_received:1000\n' > "$R4_CASE_DIR/ss.out"
  assert_equal "$(tcp_info_rtt_ms 2606:4700:4700:0000:0000:0000:0000:1111 5201)" 26.125
}

test_ss_rtt_rejects_unrelated_and_local_endpoint() {
  setup_ss_fixture
  printf 'ESTAB 0 0 8.8.8.8:5201 18.8.8.8:5201\n cubic rtt:999.125/1 bytes_received:1000\n' > "$R4_CASE_DIR/ss.out"
  assert_equal "$(tcp_info_rtt_ms 8.8.8.8 5201)" ''
}

test_ss_snapshot_exact_remote_ipv4() {
  setup_ss_fixture
  cat > "$R4_CASE_DIR/ss.out" <<'EOF'
ESTAB 0 0 1.0.0.1:40000 18.8.8.8:443
 cubic retrans:0/9 data_segs_out:900 segs_out:902 bytes_retrans:9000
ESTAB 0 0 8.8.8.8:443 9.9.9.9:443
 cubic retrans:0/8 data_segs_out:800 segs_out:802 bytes_retrans:8000
ESTAB 0 0 1.0.0.1:40000 8.8.8.8:4430
 cubic retrans:0/7 data_segs_out:700 segs_out:702 bytes_retrans:7000
ESTAB 0 0 1.0.0.1:40000 8.8.8.8:443
 cubic retrans:0/2 data_segs_out:100 segs_out:102 bytes_retrans:100
ESTAB 0 0 1.0.0.1:40000 18.8.8.8:443
 cubic retrans:0/6 data_segs_out:600 segs_out:602 bytes_retrans:6000
EOF
  assert_equal "$(speedtest_tcp_info_ss_snapshot 8.8.8.8 -4)" '2|100|102|100'
}

test_ss_snapshot_normalizes_ipv6_without_state() {
  setup_ss_fixture
  printf '0 0 [2001:4860::2]:40000 [2606:4700:4700::1111]:443\n cubic retrans:0/2 data_segs_out:100 segs_out:102 bytes_retrans:100\n' > "$R4_CASE_DIR/ss.out"
  assert_equal "$(speedtest_tcp_info_ss_snapshot 2606:4700:4700:0000:0000:0000:0000:1111 -6)" '2|100|102|100'
}

test_ss_snapshot_rejects_unrelated_and_local_endpoint() {
  setup_ss_fixture
  printf 'ESTAB 0 0 8.8.8.8:443 18.8.8.8:443\n cubic retrans:0/9 data_segs_out:900 segs_out:902 bytes_retrans:9000\n' > "$R4_CASE_DIR/ss.out"
  assert_equal "$(speedtest_tcp_info_ss_snapshot 8.8.8.8 -4)" ''
}

test_ss_snapshot_segs_out_fallback() {
  setup_ss_fixture
  printf '0 0 1.0.0.1:40000 8.8.8.8:443\n cubic segs_out:102\n' > "$R4_CASE_DIR/ss.out"
  assert_equal "$(speedtest_tcp_info_ss_snapshot 8.8.8.8 -4)" '0|0|102|0'
}

test_ss_ipv6_forms_and_unrelated_connections() {
  setup_ss_fixture
  local target endpoint
  while IFS='|' read -r target endpoint; do
    printf 'ESTAB 0 0 [2001:4860::2]:40000 [%s]:5201\n cubic rtt:27.125/1 bytes_received:1000\n' "$endpoint" > "$R4_CASE_DIR/ss.out"
    assert_equal "$(tcp_info_rtt_ms "$target" 5201)" 27.125
    printf 'ESTAB 0 0 [2001:4860::2]:40000 [%s]:443\n cubic retrans:0/2 data_segs_out:100 segs_out:102 bytes_retrans:100\n' "$endpoint" > "$R4_CASE_DIR/ss.out"
    assert_equal "$(speedtest_tcp_info_ss_snapshot "$target" -6)" '2|100|102|100'
  done <<'EOF'
2606:4700:4700::1111|2606:4700:4700:0000:0000:0000:0000:1111
2001:4860::ABCD|2001:4860:0:0:0:0:0:abcd
::ffff:8.8.8.8|0:0:0:0:0:ffff:808:808
EOF
  printf 'ESTAB 0 0 [2606:4700:4700::1111]:5201 [2606:4700:4700::1112]:5201\n cubic rtt:999/1 bytes_received:1000\n' > "$R4_CASE_DIR/ss.out"
  assert_equal "$(tcp_info_rtt_ms 2606:4700:4700::1111 5201)" ''
  printf 'ESTAB 0 0 [2606:4700:4700::1111]:443 [2606:4700:4700::1112]:443\n cubic retrans:0/9 data_segs_out:900\n' > "$R4_CASE_DIR/ss.out"
  assert_equal "$(speedtest_tcp_info_ss_snapshot 2606:4700:4700::1111 -6)" ''
}

setup_international_flow() {
  setup_iperf
  DEBUG_MODE=0
  init_privilege() { :; }; require_raw_socket_privilege() { :; }
  clear() { :; }; print_header() { :; }
  check_curl() { :; }; check_nping() { :; }; check_traceroute() { :; }; check_iperf3() { :; }
  check_nexttrace() { return 1; }
  detect_ip_stack() {
    IPV4_WORK="${R7_IPV4_WORK:-1}"
    IPV6_WORK="${R7_IPV6_WORK:-1}"
  }
  refresh_international_telegram_targets() { :; }
  require_remote_nodes() {
    REMOTE_CDN4_NODES=('北京|电信|domestic.example|8.8.8.8|443')
    REMOTE_CDN6_NODES=('北京|电信|domestic.example|2001:4860::1|443')
    if [ "${R7_EMPTY_DOMESTIC6:-0}" -eq 1 ]; then REMOTE_CDN6_NODES=(); fi
  }
  load_remote_applecdn6_nodes() { SPEEDTEST_APPLECDN6_REMOTE_LOADED=1; SPEEDTEST_APPLECDN6_NODES=(); }
  start_route_background() { :; }; wait_route_background() { :; }
  ipv6_nping_precheck() { :; }
  test_one() { printf 'OK|北京|电信|domestic.example|%s|1|1|0.00|10.000\n' "$7" > "$RESULT_DIR/${1}_${6}"; }
  show_progress() {
    [ "${1:-0}" -ne 1 ] || [ "${R7_INTERNATIONAL_RUNNING:-0}" -eq 1 ] || fail 'main disabled international tasks'
  }
  resolve_public_ipv4s() { printf 'website-ipv4\n' >> "$R4_CASE_DIR/probe.calls"; printf '8.8.8.8\n'; }
  probe_target() {
    printf 'probe-%s|%s\n' "$2" "$5" >> "$R4_CASE_DIR/probe.calls"
    printf 'OK|%s|%s|%s|%s|1|1|0.00|20.000' "$3" "$4" "$5" "$6"
  }
  INTERNATIONAL_IPERF_TARGETS=('asia|亚洲|fixture|iperf.example|5201')
  INTERNATIONAL_SITE_TARGETS=('site|site.example')
  INTERNATIONAL_CDN_TARGETS=('cdn|CDN|cdn.example')
  INTERNATIONAL_TELEGRAM_DC_TARGETS=('1|8.8.8.8|2001:4860::1|443|443')
  PARALLEL=1
}

run_international_flow_case() {
  local expected="$1" expected_families="$2"
  shift 2
  setup_international_flow
  parse_args --no-rank-upload "$@"
  eval "$(declare -f run_international_tests | sed '1s/run_international_tests/run_actual_international_tests/')"
  run_international_tests() {
    assert_equal "$INTERNATIONAL_ENABLED" 1
    assert_equal "$(international_total_task_count)" "$expected"
    R7_INTERNATIONAL_RUNNING=1
    run_actual_international_tests
    assert_equal "$INTERNATIONAL_PROGRESS_TOTAL" "$expected"
    assert_equal "$(count_international_progress)" "$expected"
    assert_equal "$RESULTS_INCOMPLETE" 0
    if [ "$DEBUG_MODE" -eq 1 ]; then
      [ -f "$RESULT_DIR/internet_1.ips" ] && [ -f "$RESULT_DIR/internet_2.ips" ] || fail 'missing debug IP fixtures'
    fi
    append_international_csv "$R4_CASE_DIR/report.csv"
    append_international_latency_csv "$R4_CASE_DIR/report.csv"
    assert_equal "$(wc -l < "$R4_CASE_DIR/report.csv" | tr -d ' ')" "$expected"
    show_international_results > "$R4_CASE_DIR/display.log"
    case "$expected_families" in
      6)
        [ "$(cut -d'|' -f1 "$R4_CASE_DIR/iperf.calls" | sort -u)" = 6 ] || fail 'IPv4 iPerf ran in IPv6 mode'
        [ "$(cut -d'|' -f1 "$R4_CASE_DIR/probe.calls" | sort -u)" = probe-6 ] || fail 'IPv4 website/CDN/Telegram ran in IPv6 mode'
        ! grep -q IPv4 "$R4_CASE_DIR/report.csv" || fail 'IPv4 international CSV rows in IPv6 mode'
        grep -q '节点-IPv6' "$R4_CASE_DIR/display.log" || fail 'missing IPv6 international display'
        ! grep -q '节点-IPv4' "$R4_CASE_DIR/display.log" || fail 'IPv4 international display in IPv6 mode'
        ;;
      4)
        assert_equal "$(cut -d'|' -f1 "$R4_CASE_DIR/iperf.calls" | sort -u)" 4
        grep -q website-ipv4 "$R4_CASE_DIR/probe.calls" || fail 'IPv4 website/CDN tasks missing'
        ! grep -q IPv6 "$R4_CASE_DIR/report.csv" || fail 'IPv6 international CSV rows in IPv4 mode'
        ;;
      both)
        assert_equal "$(cut -d'|' -f1 "$R4_CASE_DIR/iperf.calls" | sort -u | paste -sd, -)" 4,6
        grep -q website-ipv4 "$R4_CASE_DIR/probe.calls" || fail 'default website/CDN tasks missing'
        grep -q 'probe-4' "$R4_CASE_DIR/probe.calls" || fail 'default IPv4 Telegram missing'
        grep -q 'probe-6' "$R4_CASE_DIR/probe.calls" || fail 'default IPv6 Telegram missing'
        ;;
    esac
    exit 0
  }
  main
  fail 'main did not execute international tasks'
}
test_intl_ipv6_main_flow() { run_international_flow_case 3 6 --intl -v6; }
test_intl_ipv6_all_flow() { R7_IPV4_WORK=0; run_international_flow_case 3 6 --all; }
test_intl_ipv6_all_without_domestic_nodes() {
  R7_IPV4_WORK=0
  R7_EMPTY_DOMESTIC6=1
  run_international_flow_case 3 6 --all
}
test_intl_ipv6_default_main_flow() { R7_IPV4_WORK=0; run_international_flow_case 3 6 --intl --province bj; }
test_intl_ipv6_default_only_flow() { R7_IPV4_WORK=0; run_international_flow_case 3 6 --intl; }
test_intl_ipv6_without_domestic_nodes() { R7_EMPTY_DOMESTIC6=1; run_international_flow_case 3 6 --intl -v6; }
test_intl_ipv4_main_flow() { run_international_flow_case 5 4 --intl -v4; }
test_intl_default_flow() { run_international_flow_case 8 both --intl; }
test_international_debug_progress_matches_results() { run_international_flow_case 5 4 --intl -v4 --debug; }

test_international_progress_ignores_debug_ips() {
  load_core
  : > "$RESULT_DIR/internet_1"
  : > "$RESULT_DIR/internet_1.ips"
  : > "$RESULT_DIR/internet_2.ips"
  RESULTS_INCOMPLETE=0
  check_worker_results "$(count_international_progress)" 2 国际互联 > "$R4_CASE_DIR/progress.log" 2>&1
  printf 'international results=%s; incomplete=%s\n' "$(count_international_progress)" "$RESULTS_INCOMPLETE"
  assert_equal "$(count_international_progress)" 1
  assert_equal "$RESULTS_INCOMPLETE" 1
  grep -q '结果 1/2' "$R4_CASE_DIR/progress.log" || fail 'debug IP files masked missing international result'
}

test_intl_ipv6_unavailable_skips_cleanly() {
  setup_international_flow
  R7_IPV6_WORK=0
  parse_args --intl -v6 --no-rank-upload
  local status=0
  (main) > "$R4_CASE_DIR/main.log" 2>&1 || status=$?
  assert_equal "$status" 0
  grep -q '没有可执行的国际互联任务' "$R4_CASE_DIR/main.log" || fail 'missing international skip reason'
  [ ! -e "$R4_CASE_DIR/iperf.calls" ] && [ ! -e "$R4_CASE_DIR/probe.calls" ] || fail 'unavailable IPv6 launched international probes'
}

test_intl_ipv6_empty_targets_skip() {
  setup_international_flow
  parse_args --intl -v6 --no-rank-upload
  IPV6_WORK=1
  INTERNATIONAL_IPERF_TARGETS=()
  INTERNATIONAL_TELEGRAM_DC_TARGETS=()
  assert_equal "$(international_total_task_count)" 0
  run_international_tests > "$R4_CASE_DIR/international.log" 2>&1
  assert_equal "$INTERNATIONAL_PROGRESS_TOTAL" 0
  grep -q '没有可执行的国际互联任务' "$R4_CASE_DIR/international.log" || fail 'empty IPv6 task list was not explained'
  [ ! -e "$R4_CASE_DIR/iperf.calls" ] && [ ! -e "$R4_CASE_DIR/probe.calls" ] || fail 'empty IPv6 task list launched IPv4 tasks'
}

if [ "${1:-}" = --case ]; then
  "$2"
  exit 0
fi

RUN_ROOT=${R4_TEST_RUN_ROOT:-$REPO_ROOT/artifacts/tmp/test-runs}
mkdir -p "$RUN_ROOT"
RUN_DIR=$(mktemp -d "$RUN_ROOT/international-and-speedtest.XXXXXX")
export R4_REPO_ROOT="$REPO_ROOT"
tests=(
  test_tos_unterminated_row test_tos_crlf test_tos_invalid_ipv4 test_tos_private_ipv4
  test_tos_loopback_ipv4 test_tos_cgnat_ipv4 test_tos_link_local_ipv4 test_tos_wrong_family test_tos_mixed_nodes
  test_apple6_unterminated_row test_apple6_crlf test_apple6_nonpublic_addresses
  test_iperf_timeout_upload test_iperf_killed_upload test_iperf_timeout_download test_iperf_killed_download
  test_iperf_direct_timeout_upload test_iperf_direct_killed_upload test_iperf_wait_timeout_download test_iperf_wait_killed_download
  test_iperf_success test_iperf_reverse_tcp_info test_iperf_reverse_retains_latest_tcp_info_sample
  test_iperf_nonzero_exit_upload test_iperf_nonzero_exit_download test_iperf_signal_exit_upload test_iperf_signal_exit_download
  test_iperf_ipv6_ports test_iperf_stops_on_success test_iperf_retries_after_timeout
  test_iperf_primary_fallback_limits test_iperf_refusal_limit test_iperf_unreachable_stops
  test_iperf_shared_deadline test_iperf_remaining_timeout
  test_apple_download_http500 test_apple_upload_http500 test_apple_download_reset test_apple_upload_reset
  test_apple_download_ok test_apple_upload_ok test_apple_download_timed_prefix test_apple_upload_timed_prefix
  test_apple_download_early_timeout test_apple_upload_early_timeout
  test_apple_download_timeout_http500 test_apple_upload_timeout_http500
  test_apple_download_empty_timeout test_apple_upload_empty_timeout
  test_apple_strict_download_ok test_apple_strict_upload_ok
  test_apple_strict_download_timed_prefix test_apple_strict_upload_timed_prefix
  test_apple_strict_upload_413 test_apple_regular_upload_413
  test_apple_upload_producer_sigpipe test_apple_strict_upload_producer_sigpipe test_apple_failure_csv_and_display
  test_http_probe_headers test_http_probe_optional test_international_weighted_results
  test_telegram_csv_family test_iperf_csv_fields test_speedtest_csv_partial_failure
  test_rank_counter_start_failure_survives_subshell test_rank_counter_read_failure_survives_subshell
  test_rank_counter_zero_survives_subshell test_rank_counter_success_keeps_credentials
  test_rank_invalid_probe_returns_existing_status
  test_ss_rtt_exact_remote_ipv4 test_ss_rtt_normalizes_ipv6_without_state
  test_ss_rtt_rejects_unrelated_and_local_endpoint test_ss_snapshot_exact_remote_ipv4
  test_ss_snapshot_normalizes_ipv6_without_state test_ss_snapshot_rejects_unrelated_and_local_endpoint
  test_ss_snapshot_segs_out_fallback
  test_ss_ipv6_forms_and_unrelated_connections
  test_intl_ipv6_main_flow test_intl_ipv6_all_flow test_intl_ipv6_without_domestic_nodes test_intl_ipv4_main_flow test_intl_default_flow
  test_intl_ipv6_all_without_domestic_nodes test_intl_ipv6_default_main_flow test_intl_ipv6_default_only_flow
  test_international_progress_ignores_debug_ips test_international_debug_progress_matches_results
  test_intl_ipv6_unavailable_skips_cleanly test_intl_ipv6_empty_targets_skip
)
if [ "$#" -gt 0 ]; then tests=("$@"); fi
passed=0; failed=0
for test_name in "${tests[@]}"; do
  export R4_CASE_DIR="$RUN_DIR/$test_name"
  export TMPDIR="$R4_CASE_DIR/tmp"
  mkdir -p "$TMPDIR"
  if timeout 30 env -i PATH="$PATH" HOME="${HOME:-}" TMPDIR="$TMPDIR" \
    R4_CASE_DIR="$R4_CASE_DIR" R4_REPO_ROOT="$REPO_ROOT" R4_CORE_SOURCE="$CORE_SOURCE" \
    LANG="${LANG:-}" LC_ALL="${LC_ALL:-}" SYSTEMROOT="${SYSTEMROOT:-}" WINDIR="${WINDIR:-}" \
    bash "$0" --case "$test_name" > "$R4_CASE_DIR/output.log" 2>&1; then
    printf 'PASS %s\n' "$test_name"
    passed=$((passed + 1))
  else
    status=$?
    printf 'FAIL %s (exit %s)\n' "$test_name" "$status"
    cat "$R4_CASE_DIR/output.log"
    failed=$((failed + 1))
  fi
done
printf '\n%s passed; %s failed\nArtifacts: %s\n' "$passed" "$failed" "$RUN_DIR"
[ "$failed" -eq 0 ]
