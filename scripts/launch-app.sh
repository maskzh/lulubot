#!/usr/bin/env bash
# 以接近 Finder / LaunchServices 的干净环境拉起 LuluBot.app，避免把当前 CLI / Agent 的环境变量透传给 App
set -euo pipefail

# 默认安装位置，也支持传入其它 .app 路径
APP_PATH="${1:-/Applications/LuluBot.app}"

if [ ! -d "$APP_PATH" ]; then
  echo "找不到 App：$APP_PATH" >&2
  exit 1
fi

# 极简干净环境：只保留系统基础变量，与 Finder 启动 GUI 应用一致
ENV_ARGS=(
  "HOME=${HOME:-/Users/$(id -un)}"
  "USER=${USER:-$(id -un)}"
  "LOGNAME=${LOGNAME:-$(id -un)}"
  "SHELL=${SHELL:-/bin/zsh}"
  "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
  "TMPDIR=${TMPDIR:-/tmp}"
)
if [ -n "${SSH_AUTH_SOCK:-}" ]; then
  ENV_ARGS+=("SSH_AUTH_SOCK=$SSH_AUTH_SOCK")
fi

exec /usr/bin/env -i "${ENV_ARGS[@]}" /usr/bin/open -a "$APP_PATH"
