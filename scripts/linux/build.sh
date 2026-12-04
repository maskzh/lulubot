#!/usr/bin/env bash
# 用 Static Linux SDK 构建完全静态的 lulubot-server / lulubot-mcp / lulubot，输出到 dist/linux-<arch>/。
# 需要 swift.org 官方工具链（Xcode 自带的编译器与 SDK 不兼容）与对应版本的 static-linux SDK：
#   swift sdk install https://download.swift.org/swift-6.4.2-release/static-sdk/swift-6.4.2-RELEASE/swift-6.4.2-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
# 目标架构：x86_64 或 aarch64
ARCH="${1:-x86_64}"
SDK="${ARCH}-swift-linux-musl"
OUT_DIR="${ROOT_DIR}/dist/linux-${ARCH}"

cd "${ROOT_DIR}"
for product in lulubot-server lulubot-mcp lulubot-cli; do
  # -s：去掉符号表，静态链接产物从约 185 MB 降到几十 MB
  swift build -c release --swift-sdk "${SDK}" --scratch-path .build-linux --product "${product}" -Xlinker -s
done
BIN_DIR="$(swift build -c release --swift-sdk "${SDK}" --scratch-path .build-linux --show-bin-path)"
mkdir -p "${OUT_DIR}"
cp "${BIN_DIR}/lulubot-server" "${BIN_DIR}/lulubot-mcp" "${OUT_DIR}/"
# 与 macOS App 包内一致，命令行客户端改名为 lulubot
cp "${BIN_DIR}/lulubot-cli" "${OUT_DIR}/lulubot"
echo "${OUT_DIR}"
