#!/usr/bin/env bash
# 节点接口、省份筛选和回程路由回归；网络与探测命令由桩接管。
set -euo pipefail

REPO_ROOT=${R2_REPO_ROOT:-$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}
CORE_SOURCE=${R2_CORE_SOURCE:-$REPO_ROOT/runTcpQuality-core.sh}

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_equal() { [ "$1" = "$2" ] || fail "expected <$2>, got <$1>"; }

load_core() {
  source <(sed '/^bootstrap_nixos_environment /d; /^parse_args /,$d' "$CORE_SOURCE")
  trap - EXIT
}

mock_nodes() {
  curl() {
    printf '%s\n' "$*" >> "$R2_CASE_DIR/curl.args"
    if [ "${R2_CURL_ERROR:-0}" -ne 0 ]; then
      printf 'fixture transport failure\n' >&2
      [ "$1" != -4 ] || return 7
      return "$R2_CURL_ERROR"
    fi
    cat "$R2_CASE_DIR/nodes.tsv"
  }
}

test_nodes_counts_and_backup() {
  load_core; mock_nodes
  printf '%s\n' \
    $'type\tfamily\tprovince\tisp\thost\tip\tport\ttarget\tbackup_host\tbackup_ip\tbackup_port\tbackup_target' \
    $'cdn\t4\t北京\t电信\tnode.example\t8.8.8.8\t80\t\tbackup.example\t1.1.1.1\t443\t' \
    $'cdn\t6\t上海\t联通\tnode6.example\t2001:4860::1\t443' \
    $'cernet\t4\t北京\t教育网\tedu.example\t101.4.1.1\t443' \
    $'cernet2\t6\t上海\t教育网\tedu6.example\t2001:da8::1\t443' \
    $'telegram\t4\tDC1\t\t\t149.154.175.50\t443' > "$R2_CASE_DIR/nodes.tsv"
  load_remote_nodes all
  assert_equal "$(count_cdn_nodes 4)/$(count_cdn_nodes 6)/$(count_cernet_nodes)/$(count_cernet2_nodes)" '1/1/1/1'
  assert_equal "${REMOTE_CDN4_NODES[0]}" '北京|电信|node.example|8.8.8.8|80|backup.example|1.1.1.1|443'
  add_province_filter bj
  assert_equal "$(count_cdn_nodes 4)/$(count_cdn_nodes 6)/$(count_cernet_nodes)/$(count_cernet2_nodes)" '1/0/1/0'
}

test_nodes_unterminated_last_row() {
  load_core; mock_nodes
  printf 'cdn\t4\t北京\t电信\tnode.example\t8.8.8.8\t80' > "$R2_CASE_DIR/nodes.tsv"
  load_remote_nodes v4 || fail 'valid final row without newline was lost'
  assert_equal "$(count_cdn_nodes 4)" 1
}

test_nodes_crlf() {
  load_core; mock_nodes
  printf 'cdn\t4\t北京\t电信\tnode.example\t8.8.8.8\t80\r\n' > "$R2_CASE_DIR/nodes.tsv"
  load_remote_nodes v4
  assert_equal "${REMOTE_CDN4_NODES[0]}" '北京|电信|node.example|8.8.8.8|80|||80'
}

test_nodes_invalid_ports() {
  load_core; mock_nodes
  local value
  for value in 0 -1 65536 eighty 18446744073709551616; do
    printf 'cdn\t4\t北京\t电信\tnode.example\t8.8.8.8\t%s\n' "$value"
  done > "$R2_CASE_DIR/nodes.tsv"
  printf 'cdn\t4\t上海\t联通\tnode.example\t1.1.1.1\t00080\n' >> "$R2_CASE_DIR/nodes.tsv"
  load_remote_nodes v4
  assert_equal "$(count_cdn_nodes 4)" 1
  assert_equal "${REMOTE_CDN4_NODES[0]}" '上海|联通|node.example|1.1.1.1|80|||80'
}

test_nodes_invalid_addresses() {
  load_core; mock_nodes
  local family ip
  while read -r family ip; do
    printf 'cdn\t%s\t北京\t电信\tnode.example\t%s\t80\n' "$family" "$ip"
  done > "$R2_CASE_DIR/nodes.tsv" <<'EOF'
4 not-an-ip
4 999.1.1.1
4 --help
4 2001:4860::1
6 8.8.8.8
6 2001:4860:1
6 2001::4860::1
6 2001:12345::1
6 :1::2
6 1::2:
6 ::2
6 0:0:0:0:0:0:0:2
EOF
  printf 'cdn\t6\t上海\t联通\tnode6.example\t2001:4860::1\t443\n' >> "$R2_CASE_DIR/nodes.tsv"
  load_remote_nodes cdn
  assert_equal "$(count_cdn_nodes 4)/$(count_cdn_nodes 6)" '0/1'
}

test_nodes_invalid_backup() {
  load_core; mock_nodes
  printf '%s\n' \
    $'cdn\t4\t北京\t电信\tnode.example\t8.8.8.8\t80\t\tbackup.example\t--help\t443\t' \
    $'cdn\t4\t上海\t联通\tnode.example\t1.1.1.1\t80\t\tbackup.example\t8.8.4.4\t65536\t' > "$R2_CASE_DIR/nodes.tsv"
  load_remote_nodes v4
  assert_equal "$(count_cdn_nodes 4)" 2
  assert_equal "${REMOTE_CDN4_NODES[0]}" '北京|电信|node.example|8.8.8.8|80|||80'
  assert_equal "${REMOTE_CDN4_NODES[1]}" '上海|联通|node.example|1.1.1.1|80|||80'
}

test_nodes_empty_response() {
  load_core; mock_nodes
  : > "$R2_CASE_DIR/nodes.tsv"
  if load_remote_nodes v4; then fail 'empty response accepted'; fi
  assert_equal "$REMOTE_NODES_LOADED" 0
  printf '<html>unavailable</html>\n' > "$R2_CASE_DIR/nodes.tsv"
  if load_remote_nodes v4; then fail 'HTML response accepted'; fi
}

test_nodes_scope_response() {
  load_core; mock_nodes
  local scope type family ip province
  while read -r scope type family ip province; do
    printf '%s\t%s\t%s\t电信\tnode.example\t%s\t443\n' \
      "$type" "$family" "$province" "$ip" > "$R2_CASE_DIR/nodes.tsv"
    if load_remote_nodes "$scope"; then fail "$scope accepted only unrelated nodes"; fi
  done <<'EOF'
v4 cdn 6 2001:4860::1 北京
v6 cdn 4 8.8.8.8 北京
cdn cernet 4 101.4.1.1 北京
cernet cdn 4 8.8.8.8 北京
all telegram 4 149.154.175.50 DC1
EOF
}

test_nodes_transport_status() {
  load_core; mock_nodes
  R2_CURL_ERROR=28
  if load_remote_nodes v4; then fail 'transport failure accepted'; fi
  assert_equal "$GET_NODES_LAST_STATUS" 28
  [ -n "$GET_NODES_LAST_ERROR" ] || fail 'curl error missing'
  assert_equal "$(wc -l < "$R2_CASE_DIR/curl.args" | tr -d ' ')" 2
}

test_nodes_success_resets_error() {
  load_core; mock_nodes
  R2_CURL_ERROR=28
  if load_remote_nodes v4; then fail 'transport failure accepted'; fi
  R2_CURL_ERROR=0
  GET_NODES_URL='https://nodes.example/getNodes?custom=1'
  printf 'cdn\t4\t北京\t电信\tnode.example\t8.8.8.8\t80\n' > "$R2_CASE_DIR/nodes.tsv"
  load_remote_nodes v4
  assert_equal "$GET_NODES_LAST_STATUS/$GET_NODES_LAST_ERROR" '0/'
  assert_equal "$GET_NODES_LAST_URL" 'https://nodes.example/getNodes?custom=1&format=tsv&scope=v4'
}

test_nodes_ipv4_transport_fallback() {
  load_core
  printf 'cdn\t6\t北京\t电信\tnode6.example\t2001:4860::1\t443\n' > "$R2_CASE_DIR/nodes.tsv"
  curl() {
    printf '%s\n' "$*" >> "$R2_CASE_DIR/curl.args"
    [ "$1" != -4 ] || return 7
    cat "$R2_CASE_DIR/nodes.tsv"
  }
  load_remote_nodes v6
  assert_equal "$(count_cdn_nodes 6)/$GET_NODES_LAST_STATUS/$GET_NODES_LAST_ERROR" '1/0/'
  assert_equal "$(wc -l < "$R2_CASE_DIR/curl.args" | tr -d ' ')" 2
}

test_telegram_empty_with_existing_cdn() {
  load_core; mock_nodes
  REMOTE_CDN4_NODES=('北京|电信|node.example|8.8.8.8|80')
  : > "$R2_CASE_DIR/nodes.tsv"
  if load_remote_nodes telegram; then fail 'unrelated CDN nodes hid empty Telegram response'; fi
  assert_equal "$(count_cdn_nodes 4)" 1
}

test_telegram_partial_and_cached() {
  load_core; mock_nodes
  REMOTE_CDN4_NODES=('北京|电信|node.example|8.8.8.8|80')
  printf '%s\n' \
    $'telegram\t4\tDC2\t\t\t149.154.167.40\t8443' \
    $'telegram\t6\tDC2\t\t\t2001:67c:4e8:f002::b\t443' \
    $'telegram\t4\tconstructor\t\t\t149.154.167.50\t443' > "$R2_CASE_DIR/nodes.tsv"
  refresh_international_telegram_targets
  assert_equal "${#INTERNATIONAL_TELEGRAM_DC_TARGETS[@]}" 5
  assert_equal "${INTERNATIONAL_TELEGRAM_DC_TARGETS[0]}" '1|149.154.175.50|2001:b28:f23d:f001::a|443|443'
  assert_equal "${INTERNATIONAL_TELEGRAM_DC_TARGETS[1]}" '2|149.154.167.40|2001:67c:4e8:f002::b|8443|443'
  assert_equal "$(count_cdn_nodes 4)" 1
  refresh_international_telegram_targets
  assert_equal "$(wc -l < "$R2_CASE_DIR/curl.args" | tr -d ' ')" 1
}

test_telegram_invalid_uses_bootstrap() {
  load_core; mock_nodes
  printf '%s\n' \
    $'telegram\t4\tDC1\t\t\t--help\t443' \
    $'telegram\t6\tDC2\t\t\t2001:4860::1\t65536' > "$R2_CASE_DIR/nodes.tsv"
  if refresh_international_telegram_targets; then fail 'invalid Telegram response replaced bootstrap'; fi
  assert_equal "${INTERNATIONAL_TELEGRAM_DC_TARGETS[0]}" '1|149.154.175.50|2001:b28:f23d:f001::a|443|443'
}

test_province_mappings() {
  load_core
  local code province
  while read -r code province; do
    assert_equal "$(province_from_code "$code")" "$province"
    assert_equal "$(province_from_code "$province")" "$province"
  done <<'EOF'
HE 河北
SX 山西
LN 辽宁
JL 吉林
HL 黑龙江
JS 江苏
ZJ 浙江
AH 安徽
FJ 福建
JX 江西
SD 山东
HA 河南
HB 湖北
HN 湖南
GD 广东
HI 海南
SC 四川
GZ 贵州
YN 云南
SN 陕西
GS 甘肃
QH 青海
NM 内蒙古
GX 广西
XZ 西藏
NX 宁夏
XJ 新疆
BJ 北京
TJ 天津
SH 上海
CQ 重庆
EOF
}

test_province_deduplication() {
  load_core
  parse_args --province BJ -bj --province 北京 --province sh -SH
  assert_equal "$(province_filter_text)" '北京、上海'
  province_selected 北京 || fail 'Beijing not selected'
  if province_selected 广东; then fail 'unselected province accepted'; fi
}

test_province_unknown_codes() {
  load_core
  local value
  for value in '' unknown constructor toString __proto__ 'bj|上海' '--bj'; do
    if province_from_code "$value"; then fail "unknown province accepted: $value"; fi
  done
}

test_province_scope_combinations() {
  load_core
  parse_args --province bj --all --v4
  assert_equal "$(node_scope)/$(province_filter_text)" 'all/北京'
  load_core
  parse_args --province sh --cernet --v6
  assert_equal "$(node_scope)/$(province_filter_text)" 'cernet/上海'
  load_core
  parse_args --province gd --all --cernet --only-large
  assert_equal "$(node_scope)/$(province_filter_text)" 'v4/广东'
}

test_empty_node_lists() {
  load_core
  assert_equal "$(print_cdn_entries 4)" ''
  assert_equal "$(print_cernet_entries)" ''
  assert_equal "$(print_cernet2_entries)" ''
  assert_equal "$(count_selected_cdn_nodes 4)" 0
  set_route_progress_total 1 1 1 1 1
  assert_equal "$ROUTE_PROGRESS_TOTAL" 0
}

test_empty_route_collectors() {
  load_core
  route_trace_one() { printf 'unexpected probe\n' >> "$R2_CASE_DIR/probes"; }
  collect_route_labels 4 "$R2_CASE_DIR/routes"
  collect_education_route_labels 4 "$R2_CASE_DIR/edu4"
  collect_education_route_labels 6 "$R2_CASE_DIR/edu6"
  [ ! -e "$R2_CASE_DIR/probes" ] || fail 'empty lists scheduled phantom probes'
}

test_trace_ipv6_case_and_compression() {
  load_core
  printf '%s\n' '# header 2001:4860::9999' 'target 2001:4860::9999' \
    ' 1  2001:DA8::1  0.5 ms' ' 2  2408::  0.6 ms' > "$R2_CASE_DIR/trace"
  assert_equal "$(extract_trace_ips "$R2_CASE_DIR/trace")" $'2001:da8::1\n2408::'
}

test_trace_rejects_invalid_ipv6() {
  load_core
  printf '%s\n' ' 1  FE80::1  0.5 ms' ' 2  FD12::1  0.5 ms' \
    ' 3  FF02::1  0.5 ms' ' 4  2001::1234::1  0.5 ms' \
    ' 5  2001:12345::1  0.5 ms' ' 6  2001:4860:1  0.5 ms' \
    ' 7  :1::2  0.5 ms' ' 8  1::2:  0.5 ms' ' 9  ::2  0.5 ms' \
    '10  0:0:0:0:0:0:0:2  0.5 ms' > "$R2_CASE_DIR/trace"
  assert_equal "$(extract_trace_ips "$R2_CASE_DIR/trace")" ''
}

test_route_asn_for_uppercase_ipv6() {
  load_core
  printf '%s\n' ' 1  2001:4860:ABCD::1  0.5 ms' > "$R2_CASE_DIR/trace"
  printf '%s\n' '2001:4860:abcd::1|4134|CHINANET' > "$R2_CASE_DIR/asn"
  extract_trace_ips "$R2_CASE_DIR/trace" > "$R2_CASE_DIR/ips"
  assert_equal "$(route_label_from_ip_trace "$R2_CASE_DIR/trace" "$R2_CASE_DIR/asn" "$R2_CASE_DIR/ips" 电信)" 163
}

test_route_failure_results() {
  load_core
  traceroute() { printf 'socket: Operation not permitted\n'; return 1; }
  route_trace_one 4 tcp 北京 电信 node.example 1 80 8.8.8.8
  assert_equal "$(cat "$RESULT_DIR/route_1")" 'FAIL|北京|电信|tcp|node.example|PERMISSION'
  route_trace_one 4 udp 北京 电信 node.example 2 80 ''
  assert_equal "$(cat "$RESULT_DIR/route_2")" 'FAIL|北京|电信|udp|node.example|NO_NODE_IP'
  nexttrace-tiny() { printf 'usage: invalid arguments 8.8.8.8\n'; return 2; }
  route_trace_one 4 nexttrace 北京 电信 node.example 3 80 8.8.8.8
  assert_equal "$(cat "$RESULT_DIR/route_3")" 'FAIL|北京|电信|nexttrace|node.example|NEXTTRACE_ERROR'
}

test_route_tcp_and_udp_contract() {
  load_core
  traceroute() {
    printf '%s\n' "$*" >> "$R2_CASE_DIR/traceroute.args"
    printf ' 1  202.97.1.1  0.5 ms\n'
  }
  route_trace_one 4 tcp 北京 电信 node.example 1 443 8.8.8.8
  route_trace_one 6 udp 上海 联通 node6.example 2 8443 2001:4860::1
  assert_equal "$(cat "$R2_CASE_DIR/traceroute.args")" $'-n -4 -T -p 443 -q 3 -w 2 -m 30 8.8.8.8 44\n-n -6 -U -p 8443 -q 3 -w 2 -m 30 2001:4860::1 44'
  assert_equal "$(cat "$RESULT_DIR/route_1")" 'TRACE|北京|电信|tcp|node.example|1'
  assert_equal "$(cat "$RESULT_DIR/route_2")" 'TRACE|上海|联通|udp|node6.example|2'
}

test_route_nexttrace_packet_length() {
  load_core
  nexttrace-tiny() {
    printf '%s\n' "$*" > "$R2_CASE_DIR/nexttrace.args"
    printf ' 1  202.97.1.1  0.5 ms\n'
  }
  route_trace_one 4 nexttrace 北京 电信 node.example 1 443 8.8.8.8 large 1200
  assert_equal "$(cat "$R2_CASE_DIR/nexttrace.args")" '-4 -T -p 443 --psize 1200 -M -d disable-geoip -n -q 3 -m 30 8.8.8.8'
  assert_equal "$(cat "$RESULT_DIR/large_1")" 'TRACE|北京|电信|nexttrace|node.example|1'
}

test_route_10099_hidden_retry() {
  load_core
  traceroute() {
    printf 'call\n' >> "$R2_CASE_DIR/traceroute.calls"
    printf '%s\n' ' 1  103.214.1.1  0.5 ms' ' 2  * * *' ' 3  * * *' ' 4  202.97.1.1  0.5 ms'
  }
  route_trace_one 4 tcp 北京 联通 node.example 1 443 8.8.8.8
  assert_equal "$(wc -l < "$R2_CASE_DIR/traceroute.calls" | tr -d ' ')" 2
  assert_equal "$(cat "$RESULT_DIR/route_1")" 'TRACE|北京|联通|tcp|node.example|1'
}

test_route_mode_missing_worker() {
  load_core
  ROUTE_MODE=1
  IPV4_WORK=1
  check_curl() { :; }; check_traceroute() { :; }; show_progress() { :; }
  require_remote_nodes() { REMOTE_CDN4_NODES=('北京|电信|node.example|8.8.8.8|80'); }
  route_trace_one() { :; }
  run_route_mode 4 > "$R2_CASE_DIR/route.out" 2>&1
  assert_equal "$RESULTS_INCOMPLETE" 1
}

test_education_route_classification() {
  load_core
  printf '%s\n' '123.255.88.1' '2001:da8::1' > "$R2_CASE_DIR/ips"
  : > "$R2_CASE_DIR/asn"
  : > "$R2_CASE_DIR/trace"
  assert_equal "$(education_route_label_from_ip_trace "$R2_CASE_DIR/trace" "$R2_CASE_DIR/asn" "$R2_CASE_DIR/ips" 6)" HKIX
}

test_route_background_failure() {
  load_core
  ROUTE_PROGRESS_TOTAL=1
  collect_route_labels() {
    printf 'TRACE|北京|电信|tcp|node.example|1\n' > "$RESULT_DIR/summary_route4_1"
    return 17
  }
  start_route_background "$R2_CASE_DIR/routes4" "$R2_CASE_DIR/routes6" 1 0 1 0
  wait_route_background > "$R2_CASE_DIR/wait.out" 2>&1
  assert_equal "$RESULTS_INCOMPLETE" 1
}

if [ "${1:-}" = --case ]; then
  "$2"
  exit 0
fi

mkdir -p "$REPO_ROOT/artifacts/test-runs"
RUN_DIR=$(mktemp -d "$REPO_ROOT/artifacts/test-runs/nodes-and-routes.XXXXXX")
export R2_REPO_ROOT="$REPO_ROOT"
tests=(
  test_nodes_counts_and_backup test_nodes_unterminated_last_row test_nodes_crlf
  test_nodes_invalid_ports test_nodes_invalid_addresses test_nodes_invalid_backup
  test_nodes_empty_response test_nodes_scope_response test_nodes_transport_status test_nodes_success_resets_error
  test_nodes_ipv4_transport_fallback
  test_telegram_empty_with_existing_cdn test_telegram_partial_and_cached
  test_telegram_invalid_uses_bootstrap test_province_mappings test_province_deduplication
  test_province_unknown_codes test_province_scope_combinations test_empty_node_lists
  test_empty_route_collectors test_trace_ipv6_case_and_compression
  test_trace_rejects_invalid_ipv6 test_route_asn_for_uppercase_ipv6
  test_route_failure_results test_route_tcp_and_udp_contract test_route_nexttrace_packet_length
  test_route_10099_hidden_retry test_route_mode_missing_worker
  test_education_route_classification test_route_background_failure
)
if [ "$#" -gt 0 ]; then tests=("$@"); fi
passed=0; failed=0
for test_name in "${tests[@]}"; do
  export R2_CASE_DIR="$RUN_DIR/$test_name"
  export TMPDIR="$R2_CASE_DIR/tmp"
  mkdir -p "$TMPDIR"
  if bash "$0" --case "$test_name" > "$R2_CASE_DIR/output.log" 2>&1; then
    printf 'PASS %s\n' "$test_name"
    passed=$((passed + 1))
  else
    status=$?
    printf 'FAIL %s (exit %s)\n' "$test_name" "$status"
    cat "$R2_CASE_DIR/output.log"
    failed=$((failed + 1))
  fi
done
printf '\n%s passed; %s failed\nArtifacts: %s\n' "$passed" "$failed" "$RUN_DIR"
[ "$failed" -eq 0 ]
