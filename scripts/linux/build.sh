#!/usr/bin/env bash
# 用 Static Linux SDK 静态构建，输出到 dist/linux-<arch>/；需 swift.org 工具链与 SDK：
#   swift sdk install https://download.swift.org/swift-6.4.2-release/static-sdk/swift-6.4.2-RELEASE/swift-6.4.2-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
# 目标架构：x86_64 或 aarch64
ARCH="${1:-x86_64}"
SDK="${ARCH}-swift-linux-musl"
OUT_DIR="${ROOT_DIR}/dist/linux-${ARCH}"

cd "${ROOT_DIR}"
for product in lulubot-server lulubot-mcp lulubot-cli; do
  # 去掉符号表减小体积
  swift build -c release --swift-sdk "${SDK}" --scratch-path .build-linux --product "${product}" -Xlinker -s
done
BIN_DIR="$(swift build -c release --swift-sdk "${SDK}" --scratch-path .build-linux --show-bin-path)"
mkdir -p "${OUT_DIR}"
cp "${BIN_DIR}/lulubot-server" "${BIN_DIR}/lulubot-mcp" "${OUT_DIR}/"
# 与 App 包内一致
cp "${BIN_DIR}/lulubot-cli" "${OUT_DIR}/lulubot"
echo "${OUT_DIR}"
