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
  test_iperf_success test_iperf_reverse_tcp_info test_iperf_ipv6_ports test_iperf_stops_on_success test_iperf_retries_after_timeout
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
)
if [ "$#" -gt 0 ]; then tests=("$@"); fi
passed=0; failed=0
for test_name in "${tests[@]}"; do
  export R4_CASE_DIR="$RUN_DIR/$test_name"
  export TMPDIR="$R4_CASE_DIR/tmp"
  mkdir -p "$TMPDIR"
  if timeout 30 bash "$0" --case "$test_name" > "$R4_CASE_DIR/output.log" 2>&1; then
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
