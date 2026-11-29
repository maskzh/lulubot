#!/usr/bin/env bash
# 由 AppBundle/AppIcon.png（1024×1024 macOS 图标网格）生成 AppBundle/AppIcon.icns
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${ROOT_DIR}/AppBundle/AppIcon.png"
TMP_DIR="$(mktemp -d)"
ICONSET="${TMP_DIR}/AppIcon.iconset"
trap 'rm -rf "${TMP_DIR}"' EXIT
mkdir -p "${ICONSET}"

for size in 16 32 128 256 512; do
  sips -s format png -z "${size}" "${size}" "${SRC}" --out "${ICONSET}/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -s format png -z "${double}" "${double}" "${SRC}" --out "${ICONSET}/icon_${size}x${size}@2x.png" >/dev/null
done

iconutil -c icns "${ICONSET}" -o "${ROOT_DIR}/AppBundle/AppIcon.icns"
echo "已生成 AppBundle/AppIcon.icns"
