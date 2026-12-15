#!/usr/bin/env bash
# 使用 Go 1.27 交叉编译完全静态的 Linux 单二进制 lulubot，输出到 dist/linux-<arch>/lulubot
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
# 目标架构：amd64 或 arm64（兼容别名 x86_64 / aarch64）
RAW_ARCH="${1:-amd64}"
case "${RAW_ARCH}" in
  amd64|x86_64) ARCH="amd64" ;;
  arm64|aarch64) ARCH="arm64" ;;
  *)
    echo "不支持的 Linux 目标架构：${RAW_ARCH}（可选 amd64 / arm64）" >&2
    exit 1
    ;;
esac

OUT_DIR="${ROOT_DIR}/dist/linux-${ARCH}"
mkdir -p "${OUT_DIR}"

if command -v mise >/dev/null 2>&1; then
  GO_CMD=(mise exec -- go)
else
  GO_CMD=(go)
fi

(
  cd "${ROOT_DIR}/server"
  CGO_ENABLED=0 GOOS=linux GOARCH="${ARCH}" "${GO_CMD[@]}" build \
    -trimpath -ldflags "-s -w" \
    -o "${OUT_DIR}/lulubot" ./cmd/lulubot
)
echo "${OUT_DIR}/lulubot"
