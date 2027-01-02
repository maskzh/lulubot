#!/usr/bin/env bash
# 绘制 AppBundle/AppIcon.png（1024×1024 macOS 图标网格，白底焦糖鹿，图形定义见 FawnFacePainter.swift），再生成 AppBundle/AppIcon.icns；
# 同时生成铺满画布的 iOS 图标（Apps/iOS/.../AppIcon.appiconset/AppIcon.png），
# 以及透明底前景层：macOS 的 AppBundle/AppIcon.icon（亮色白底见 icon.json）与 iOS 的 AppIcon-Dark.png（暗色底由系统垫上）
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${ROOT_DIR}/AppBundle/AppIcon.png"
TMP_DIR="$(mktemp -d)"
ICONSET="${TMP_DIR}/AppIcon.iconset"
trap 'rm -rf "${TMP_DIR}"' EXIT
mkdir -p "${ICONSET}"

swiftc -O "${ROOT_DIR}/Sources/LuluBotCore/Support/FawnFacePainter.swift" "${ROOT_DIR}/scripts/app-icon/main.swift" -o "${TMP_DIR}/draw-app-icon"
"${TMP_DIR}/draw-app-icon" "${SRC}"
"${TMP_DIR}/draw-app-icon" --ios "${ROOT_DIR}/Apps/iOS/LuluBotiOS/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
"${TMP_DIR}/draw-app-icon" --layer "${ROOT_DIR}/Apps/iOS/LuluBotiOS/Assets.xcassets/AppIcon.appiconset/AppIcon-Dark.png"
"${TMP_DIR}/draw-app-icon" --layer "${ROOT_DIR}/AppBundle/AppIcon.icon/Assets/fawn.png"

for size in 16 32 128 256 512; do
  sips -s format png -z "${size}" "${size}" "${SRC}" --out "${ICONSET}/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -s format png -z "${double}" "${double}" "${SRC}" --out "${ICONSET}/icon_${size}x${size}@2x.png" >/dev/null
done

iconutil -c icns "${ICONSET}" -o "${ROOT_DIR}/AppBundle/AppIcon.icns"
echo "已生成 AppBundle/AppIcon.icns"
