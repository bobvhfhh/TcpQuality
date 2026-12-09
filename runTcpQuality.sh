#!/usr/bin/env bash
# ningyvu 于 2026-12-01 修改，以接入 tcpquality.org 报告服务。
#
# TcpQuality 默认入口。
#   参见 README「快速运行」：先完整下载入口，再运行，保留下载失败状态。
#
# 默认进入临时 Debian rootfs + chroot 后运行 runTcpQuality-core.sh。
# 使用 --no-rootfs 可直接在宿主环境运行 core，便于调试。
#

set -Eeuo pipefail

RAW_BASE="${TCPQUALITY_RAW_BASE:-https://raw.githubusercontent.com/bobvhfhh/TcpQuality/main}"
case "$RAW_BASE" in
  http://*|https://*) ;;
  *)
    echo "[!] TCPQUALITY_RAW_BASE 非法，已回退到项目 GitHub 源" >&2
    RAW_BASE="https://raw.githubusercontent.com/bobvhfhh/TcpQuality/main"
    ;;
esac
RAW_BASE="${RAW_BASE%/}"
export TCPQUALITY_RAW_BASE="$RAW_BASE"
if [ -z "${TCPQUALITY_ROOTFS_SOURCE_ORDER:-}" ]; then
  case "$RAW_BASE" in
    *tcpquality.ibsgss.uk*)
      export TCPQUALITY_ROOTFS_SOURCE_ORDER="ibsgss github"
      ;;
    *githubusercontent.com*|*github.com*)
      export TCPQUALITY_ROOTFS_SOURCE_ORDER="github ibsgss"
      ;;
    *)
      export TCPQUALITY_ROOTFS_SOURCE_ORDER="ibsgss github"
      ;;
  esac
fi
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd || printf '.')
LOCAL_ROOTFS="$SCRIPT_DIR/runTcpQuality-rootfs.sh"
LOCAL_CORE="$SCRIPT_DIR/runTcpQuality-core.sh"
NO_ROOTFS=0
KEEP_ROOTFS=0
ROOTFS_DEBUG=0
ALLOW_SPEEDTEST_STAGED=0
ROOTFS_DISTRO="${TCPQUALITY_ROOTFS_DISTRO:-debian}"
ROOTFS_EXTRA_ARGS=()
ROOTFS_COMMAND=(bash)
CORE_ARGS=()
TEMP_DIR=""

usage() {
  cat <<'EOF'
用法:
  bash runTcpQuality.sh [入口选项] [主脚本参数]

入口选项:
  --no-rootfs          不使用 rootfs，直接在宿主环境运行检测 core
  --rootfs-distro NAME rootfs 类型：debian 或 alpine，默认 debian
  --debug-rootfs       保留临时 rootfs，便于调试
  --allow-speedtest-staged
                       保留的 rootfs 透传选项；当前 core 不提供三段限速测速
                       普通单线程测速使用 curl，不修改 qdisc/ifb

主脚本参数:
  其余参数会原样透传给 runTcpQuality-core.sh。例如 -v4、--intl、--all。
EOF
}

cleanup() {
  if [ -n "${TEMP_DIR:-}" ] && [ -d "$TEMP_DIR" ]; then
    rm -rf -- "$TEMP_DIR"
  fi
}
trap cleanup EXIT

while [ "$#" -gt 0 ]; do
  case "$1" in
    --no-rootfs)
      NO_ROOTFS=1
      shift
      ;;
    --rootfs-distro)
      [ "$#" -ge 2 ] || { echo "[X] --rootfs-distro 缺少参数" >&2; exit 1; }
      ROOTFS_DISTRO="$2"
      shift 2
      ;;
    --debug-rootfs)
      ROOTFS_DEBUG=1
      KEEP_ROOTFS=1
      shift
      ;;
    --allow-speedtest-staged)
      ALLOW_SPEEDTEST_STAGED=1
      shift
      ;;
    --rootfs-help)
      rootfs_help_runner="$LOCAL_ROOTFS"
      if [ ! -f "$rootfs_help_runner" ]; then
        TEMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tcpquality-entry.XXXXXX")
        rootfs_help_runner="$TEMP_DIR/runTcpQuality-rootfs.sh"
        curl -fsSL --retry 3 --connect-timeout 15 --max-time 120 \
          "$RAW_BASE/runTcpQuality-rootfs.sh" -o "$rootfs_help_runner"
        [ -s "$rootfs_help_runner" ] || { echo "[X] 下载的 rootfs 运行器为空" >&2; exit 1; }
        bash -n "$rootfs_help_runner"
      fi
      bash "$rootfs_help_runner" --help
      exit $?
      ;;
    -h|--help)
      CORE_ARGS+=("--help")
      NO_ROOTFS=1
      shift
      ;;
    --)
      shift
      CORE_ARGS+=("$@")
      break
      ;;
    *)
      CORE_ARGS+=("$1")
      shift
      ;;
  esac
done

case "$ROOTFS_DISTRO" in
  debian|alpine) ;;
  *) echo "[X] --rootfs-distro 只能是 debian 或 alpine" >&2; exit 1 ;;
esac

run_core_direct() {
  local core="$LOCAL_CORE"
  if [ ! -f "$core" ]; then
    TEMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tcpquality-entry.XXXXXX")
    core="$TEMP_DIR/runTcpQuality-core.sh"
    curl -fsSL --retry 3 --connect-timeout 15 --max-time 120 \
      "$RAW_BASE/runTcpQuality-core.sh" -o "$core"
    [ -s "$core" ] || { echo "[X] 下载的 core 脚本内容为空" >&2; exit 1; }
    bash -n "$core" || { echo "[X] 下载的 core 脚本语法无效" >&2; exit 2; }
    chmod 0755 "$core"
  fi
  if [ "${#CORE_ARGS[@]}" -gt 0 ]; then
    bash "$core" "${CORE_ARGS[@]}"
  else
    bash "$core"
  fi
  exit $?
}

run_rootfs() {
  local runner="$1"
  shift
  if [ "${#CORE_ARGS[@]}" -gt 0 ]; then
    "${ROOTFS_COMMAND[@]}" "$runner" "$@" -- "${CORE_ARGS[@]}"
  else
    "${ROOTFS_COMMAND[@]}" "$runner" "$@" --
  fi
  exit $?
}

if [ "$NO_ROOTFS" -eq 1 ] || [ "${TCPQUALITY_INSIDE_ROOTFS:-0}" -eq 1 ]; then
  run_core_direct
fi

if [ "$(uname -s)" != Linux ]; then
  echo "[!] rootfs/chroot 仅支持 Linux，当前系统将直接运行 core" >&2
  run_core_direct
fi

if [ "$(id -u)" -ne 0 ]; then
  if command -v sudo >/dev/null 2>&1; then
    # 直接提权选定的 runner，保留本地 core/辅助文件，并避免复制流式入口。
    ROOTFS_COMMAND=(sudo -E bash)
  else
    echo "[X] 默认 rootfs 模式需要 root 权限；请使用 root 运行，或加 --no-rootfs 直接运行宿主模式" >&2
    exit 1
  fi
fi

ROOTFS_EXTRA_ARGS+=(--distro "$ROOTFS_DISTRO")
[ "$KEEP_ROOTFS" -eq 1 ] && ROOTFS_EXTRA_ARGS+=(--keep)
[ "$ALLOW_SPEEDTEST_STAGED" -eq 1 ] && ROOTFS_EXTRA_ARGS+=(--allow-speedtest)

if [ -f "$LOCAL_ROOTFS" ] && [ -f "$LOCAL_CORE" ]; then
  export TCPQUALITY_CORE_SCRIPT="$LOCAL_CORE"
  [ -r "$SCRIPT_DIR/tcpquality-tcpinfo.c" ] &&
    export TCPQUALITY_TCP_INFO_SOURCE="$SCRIPT_DIR/tcpquality-tcpinfo.c"
  [ -r "$SCRIPT_DIR/tcpquality-retrans-seq.bt" ] &&
    export TCPQUALITY_RETRANS_TRACE_SCRIPT_SOURCE="$SCRIPT_DIR/tcpquality-retrans-seq.bt"
  [ -r "$SCRIPT_DIR/tcpquality-retrans-skb.bt" ] &&
    export TCPQUALITY_RETRANS_TRACE_FALLBACK_SCRIPT_SOURCE="$SCRIPT_DIR/tcpquality-retrans-skb.bt"
  run_rootfs "$LOCAL_ROOTFS" "${ROOTFS_EXTRA_ARGS[@]}"
fi

TEMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tcpquality-entry.XXXXXX")
rootfs_runner="$TEMP_DIR/runTcpQuality-rootfs.sh"
core_script="$TEMP_DIR/runTcpQuality-core.sh"
curl -fsSL --retry 3 --connect-timeout 15 --max-time 120 \
  "$RAW_BASE/runTcpQuality-rootfs.sh" -o "$rootfs_runner"
[ -s "$rootfs_runner" ] || { echo "[X] 下载的 rootfs 运行器内容为空" >&2; exit 1; }
bash -n "$rootfs_runner" || { echo "[X] 下载的 rootfs 运行器语法无效" >&2; exit 2; }
curl -fsSL --retry 3 --connect-timeout 15 --max-time 120 \
  "$RAW_BASE/runTcpQuality-core.sh" -o "$core_script"
[ -s "$core_script" ] || { echo "[X] 下载的 core 脚本内容为空" >&2; exit 1; }
bash -n "$core_script" || { echo "[X] 下载的 core 脚本语法无效" >&2; exit 2; }
chmod 0755 "$rootfs_runner" "$core_script"
export TCPQUALITY_CORE_SCRIPT="$core_script"
run_rootfs "$rootfs_runner" "${ROOTFS_EXTRA_ARGS[@]}"
