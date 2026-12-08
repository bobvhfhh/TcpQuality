#!/usr/bin/env bash
# Linux 上离线编译真实 preload 源码，用系统调用桩验证短 TCP_INFO 回复。
set -euo pipefail
REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
if [ "$(uname -s)" != Linux ] || ! command -v gcc >/dev/null 2>&1; then
  printf 'SKIP TCP_INFO C tests: Linux and gcc are required\n'
  exit 0
fi
RUN_ROOT=${R6_TEST_RUN_ROOT:-$REPO_ROOT/artifacts/tmp/test-runs}
mkdir -p "$RUN_ROOT"
RUN_DIR=$(mktemp -d "$RUN_ROOT/tcpinfo.XXXXXX")
gcc -O2 -Wall -Wextra -Werror -fPIC -shared -Wl,-z,now \
  -o "$RUN_DIR/libtcpquality-tcpinfo.so" "$REPO_ROOT/tcpquality-tcpinfo.c" -ldl -pthread
LD_PRELOAD="$RUN_DIR/libtcpquality-tcpinfo.so" /bin/true
# pattern 让未初始化的尾部读取稳定暴露；显式初始化仍按源码语义执行。
gcc -O0 -Wall -Wextra -Werror -ftrivial-auto-var-init=pattern \
  -o "$RUN_DIR/test-tcpinfo" "$REPO_ROOT/tests/test-tcpinfo.c" -ldl -pthread
"$RUN_DIR/test-tcpinfo"
printf 'Artifacts: %s\n' "$RUN_DIR"
