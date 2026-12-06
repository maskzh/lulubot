#!/usr/bin/env bash
# 把 Tools/tailnet/mobile 编成 iOS 静态库并打包为 xcframework（真机 + 模拟器），供 LuluBotiOS 内置 tailnet 使用。
# 产物 Apps/iOS/Frameworks/LuluBotTailnet.xcframework 不入库，构建 iOS App 前先运行本脚本（Go 构建缓存让重复运行很快）。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# iOS 最低版本，与 Xcode 工程的 IPHONEOS_DEPLOYMENT_TARGET 一致
MIN_IOS="26.0"
OUT_DIR="${ROOT_DIR}/Apps/iOS/Frameworks"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

build_slice() {
  local sdk="$1" target="$2" dir="${WORK_DIR}/$1"
  local sysroot clang
  sysroot="$(xcrun --sdk "${sdk}" --show-sdk-path)"
  clang="$(xcrun --sdk "${sdk}" -f clang)"
  mkdir -p "${dir}/include"
  (cd "${ROOT_DIR}/Tools/tailnet" && \
    CGO_ENABLED=1 GOOS=ios GOARCH=arm64 \
    CC="${clang} -isysroot ${sysroot} -target ${target}" \
    CGO_CFLAGS="-isysroot ${sysroot} -target ${target}" \
    CGO_LDFLAGS="-isysroot ${sysroot} -target ${target}" \
    mise exec -- go build -buildmode=c-archive -trimpath -ldflags "-s -w" -o "${dir}/libLuluBotTailnet.a" ./mobile)
  mv "${dir}/libLuluBotTailnet.h" "${dir}/include/LuluBotTailnet.h"
  cat > "${dir}/include/module.modulemap" <<MAP
module LuluBotTailnet {
    header "LuluBotTailnet.h"
    link "resolv"
    export *
}
MAP
}

build_slice iphoneos "arm64-apple-ios${MIN_IOS}"
build_slice iphonesimulator "arm64-apple-ios${MIN_IOS}-simulator"

rm -rf "${OUT_DIR}/LuluBotTailnet.xcframework"
mkdir -p "${OUT_DIR}"
xcodebuild -create-xcframework \
  -library "${WORK_DIR}/iphoneos/libLuluBotTailnet.a" -headers "${WORK_DIR}/iphoneos/include" \
  -library "${WORK_DIR}/iphonesimulator/libLuluBotTailnet.a" -headers "${WORK_DIR}/iphonesimulator/include" \
  -output "${OUT_DIR}/LuluBotTailnet.xcframework" >/dev/null
echo "Built ${OUT_DIR}/LuluBotTailnet.xcframework"
