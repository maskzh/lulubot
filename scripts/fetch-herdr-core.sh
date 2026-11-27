#!/usr/bin/env bash
# 下载并校验内置用的 herdr-core（Herdr Core.app），输出其所在目录。
# 版本与 SHA-256 固定在此处，升级时同步修改；下载结果缓存在 .build/herdr-core/ 下。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# 内置的 herdr-core 版本
HC_VERSION="0.1.22"
# 与 releases.herdr.dev/core/<version>/manifest.json 一致的各架构归档 SHA-256
SHA_AARCH64="90798daadefa8d126b90ef0bcdbe9c7dda9c6cfbf011a247065ab5da348f350e"
SHA_X86_64="35144041969e870ddb4edcd2fd08fd26dfe5cee7d18e6b48adb276f90a48aa19"
# Herdr 官方发布包的代码签名要求（Apple Team ID 2W9652Q7QR）
SIGN_REQUIREMENT='=identifier "dev.herdr.core" and anchor apple generic and certificate leaf[subject.OU] = "2W9652Q7QR"'

case "$(uname -m)" in
  arm64 | aarch64) ARCH=aarch64; WANT_SHA="${SHA_AARCH64}" ;;
  x86_64) ARCH=x86_64; WANT_SHA="${SHA_X86_64}" ;;
  *) echo "不支持的架构: $(uname -m)" >&2; exit 1 ;;
esac

CACHE_DIR="${ROOT_DIR}/.build/herdr-core/${HC_VERSION}/macos-${ARCH}"
APP_PATH="${CACHE_DIR}/Herdr Core.app"

if [ ! -x "${APP_PATH}/Contents/MacOS/herdr-core" ]; then
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "${TMP_DIR}"' EXIT
  URL="https://releases.herdr.dev/core/${HC_VERSION}/herdr-core-macos-${ARCH}.tar.gz"
  echo "Downloading herdr-core ${HC_VERSION} (${ARCH})..." >&2
  curl -fsSL "${URL}" -o "${TMP_DIR}/hc.tar.gz"
  GOT_SHA="$(shasum -a 256 "${TMP_DIR}/hc.tar.gz" | cut -d' ' -f1)"
  if [ "${GOT_SHA}" != "${WANT_SHA}" ]; then
    echo "herdr-core 校验和不匹配: ${GOT_SHA}" >&2
    exit 1
  fi
  mkdir -p "${TMP_DIR}/x"
  tar -xzf "${TMP_DIR}/hc.tar.gz" -C "${TMP_DIR}/x"
  rm -rf "${CACHE_DIR}"
  mkdir -p "${CACHE_DIR}"
  cp -R "${TMP_DIR}/x/Herdr Core.app" "${TMP_DIR}/x/LICENSE" "${TMP_DIR}/x/THIRD-PARTY-NOTICES" "${CACHE_DIR}/"
fi

/usr/bin/codesign --verify --strict -R "${SIGN_REQUIREMENT}" "${APP_PATH}" >&2
echo "${CACHE_DIR}"
