#!/usr/bin/env bash
# 以隔离 LULUBOT_HOME 启动开发/验收沙箱，并在退出时自动停掉对应的 lulubot server 与 herdr-core 守护进程及状态目录。
set -euo pipefail

# 仓库根目录
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
# 默认启动的沙箱 App 可执行文件路径
DEFAULT_APP_BIN="${ROOT_DIR}/dist/LuluBot.app/Contents/MacOS/LuluBot"
# herdr-core 状态根目录
HC_STATE_ROOT="${HOME}/.local/state/herdr-core"
# 退出时等待子进程优雅结束的轮询次数（每次 0.1 秒，共 3 秒）
STOP_WAIT_TICKS=30

usage() {
  cat <<'EOF'
用法: ./scripts/run-sandbox.sh [--home <目录>] [--keep-home] [--] [命令 [参数...]]

选项:
  --home <目录>   指定隔离数据目录（退出时保留该目录，但仍会停掉并清理对应 herdr-core）
  --keep-home     保留自动创建的临时数据目录（仍会停掉并清理对应 herdr-core）
  -h, --help      显示帮助

默认命令: dist/LuluBot.app/Contents/MacOS/LuluBot
EOF
}

SANDBOX_HOME=""
AUTO_HOME=1
KEEP_HOME=0
CMD=()

while [ $# -gt 0 ]; do
  case "$1" in
    --home)
      [ $# -ge 2 ] || { echo "缺少 --home 参数" >&2; exit 1; }
      SANDBOX_HOME="$2"
      AUTO_HOME=0
      shift 2
      ;;
    --keep-home)
      KEEP_HOME=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      CMD=("$@")
      break
      ;;
    *)
      CMD=("$@")
      break
      ;;
  esac
done

if [ "${#CMD[@]}" -eq 0 ]; then
  CMD=("$DEFAULT_APP_BIN")
fi

if [ "$AUTO_HOME" -eq 1 ]; then
  SANDBOX_HOME="$(mktemp -d /tmp/lulubot-dev.XXXX)"
else
  mkdir -p "$SANDBOX_HOME"
fi
SANDBOX_HOME="$(cd "$SANDBOX_HOME" && pwd -P)"

# 严禁指向正式数据目录 ~/.lulubot
PROD_HOME="$(cd "${HOME}/.lulubot" 2>/dev/null && pwd -P || printf '%s' "${HOME}/.lulubot")"
if [ "$SANDBOX_HOME" = "$PROD_HOME" ]; then
  echo "拒绝启动：--home 不能指向正式数据目录 ${PROD_HOME}" >&2
  exit 1
fi

# 与 Go CoreSessionName 一致：lulubot-<sha256(LULUBOT_HOME) 前 4 字节 hex>
HC_SESSION="lulubot-$(printf '%s' "$SANDBOX_HOME" | shasum -a 256 | cut -c1-8)"

find_lulubot_bin() {
  local cand
  for cand in \
    "${ROOT_DIR}/dist/LuluBot.app/Contents/Helpers/lulubot" \
    "/Applications/LuluBot.app/Contents/Helpers/lulubot"; do
    if [ -x "$cand" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  command -v lulubot 2>/dev/null || true
}

find_hc_bin() {
  local cand
  for cand in \
    "${ROOT_DIR}/dist/LuluBot.app/Contents/Helpers/Herdr Core.app/Contents/MacOS/herdr-core" \
    "/Applications/LuluBot.app/Contents/Helpers/Herdr Core.app/Contents/MacOS/herdr-core"; do
    if [ -x "$cand" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  cand="$(find "${ROOT_DIR}/.build/herdr-core" -type f -name herdr-core -perm -111 2>/dev/null | head -n 1 || true)"
  if [ -n "$cand" ] && [ -x "$cand" ]; then
    printf '%s\n' "$cand"
    return 0
  fi
  command -v herdr-core 2>/dev/null || command -v hc 2>/dev/null || true
}

CHILD_PID=""
CLEANED_UP=0

cleanup() {
  if [ "$CLEANED_UP" -eq 1 ]; then
    return 0
  fi
  CLEANED_UP=1
  set +e

  if [ -n "$CHILD_PID" ] && kill -0 "$CHILD_PID" 2>/dev/null; then
    kill "$CHILD_PID" 2>/dev/null || true
    local i=0
    while kill -0 "$CHILD_PID" 2>/dev/null && [ "$i" -lt "$STOP_WAIT_TICKS" ]; do
      sleep 0.1
      i=$((i + 1))
    done
    if kill -0 "$CHILD_PID" 2>/dev/null; then
      kill -9 "$CHILD_PID" 2>/dev/null || true
    fi
    wait "$CHILD_PID" 2>/dev/null || true
  fi

  # 若沙箱 App 拉起了独立后台 server，优雅发送 shutdown（同步停止对应 herdr-core）
  local lulubot_bin hc_bin
  if [ -S "${SANDBOX_HOME}/run/server.sock" ]; then
    lulubot_bin="$(find_lulubot_bin)"
    if [ -n "$lulubot_bin" ]; then
      LULUBOT_HOME="$SANDBOX_HOME" "$lulubot_bin" stop --shutdown >/dev/null 2>&1 || true
    fi
  fi

  # 兜底停止隔离 herdr-core 守护进程并清理状态目录（严格校验哈希名，绝不碰正式 lulubot）
  hc_bin="$(find_hc_bin)"
  if [ -n "$hc_bin" ]; then
    HC_SESSION="$HC_SESSION" "$hc_bin" server stop >/dev/null 2>&1 || true
  fi
  if [[ "$HC_SESSION" =~ ^lulubot-[0-9a-f]{8}$ ]] && [ -d "${HC_STATE_ROOT}/${HC_SESSION}" ]; then
    rm -rf "${HC_STATE_ROOT}/${HC_SESSION}"
  fi

  if [ "$AUTO_HOME" -eq 1 ] && [ "$KEEP_HOME" -eq 0 ]; then
    rm -rf "$SANDBOX_HOME"
  fi
}

trap cleanup EXIT INT TERM

echo "Sandbox LULUBOT_HOME=${SANDBOX_HOME} (HC_SESSION=${HC_SESSION})" >&2

LULUBOT_HOME="$SANDBOX_HOME" "${CMD[@]}" &
CHILD_PID=$!
set +e
wait "$CHILD_PID"
EXIT_CODE=$?
set -e
CHILD_PID=""
exit "$EXIT_CODE"
