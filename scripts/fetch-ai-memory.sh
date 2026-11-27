#!/usr/bin/env bash
# 下载并校验内置的 ai-memory（以 memory 名义提供给 Bot），输出其所在目录。
# 版本与 SHA-256 固定在此处，升级时同步修改；下载结果缓存在 .build/ai-memory/ 下。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# 内置的 ai-memory 版本（Apache-2.0，github.com/alphaonedev/ai-memory-mcp）
AM_VERSION="0.10.0"
# GitHub Release 中各架构归档的 SHA-256
SHA_AARCH64="8e98ad5daef285eee88f5deee3a36019953607cf2363cd1e8632096c1e55dc05"
SHA_X86_64="e7a23aa62b1ad725dcc6c73c4a690d948116af595db99111e6d4d9217b5d2157"

case "$(uname -m)" in
  arm64 | aarch64) ARCH=aarch64; WANT_SHA="${SHA_AARCH64}" ;;
  x86_64) ARCH=x86_64; WANT_SHA="${SHA_X86_64}" ;;
  *) echo "不支持的架构: $(uname -m)" >&2; exit 1 ;;
esac

CACHE_DIR="${ROOT_DIR}/.build/ai-memory/${AM_VERSION}/macos-${ARCH}"

if [ ! -x "${CACHE_DIR}/ai-memory" ]; then
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "${TMP_DIR}"' EXIT
  URL="https://github.com/alphaonedev/ai-memory-mcp/releases/download/v${AM_VERSION}/ai-memory-${ARCH}-apple-darwin.tar.gz"
  echo "Downloading ai-memory ${AM_VERSION} (${ARCH})..." >&2
  curl -fsSL "${URL}" -o "${TMP_DIR}/am.tar.gz"
  GOT_SHA="$(shasum -a 256 "${TMP_DIR}/am.tar.gz" | cut -d' ' -f1)"
  if [ "${GOT_SHA}" != "${WANT_SHA}" ]; then
    echo "ai-memory 校验和不匹配: ${GOT_SHA}" >&2
    exit 1
  fi
  mkdir -p "${TMP_DIR}/x"
  tar -xzf "${TMP_DIR}/am.tar.gz" -C "${TMP_DIR}/x"
  rm -rf "${CACHE_DIR}"
  mkdir -p "${CACHE_DIR}"
  cp "${TMP_DIR}/x/ai-memory" "${CACHE_DIR}/ai-memory"
  chmod +x "${CACHE_DIR}/ai-memory"
fi

echo "${CACHE_DIR}"
