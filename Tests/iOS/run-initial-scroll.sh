#!/bin/bash
# 在已启动的 iOS 模拟器上运行纯文字列表首次定位回归，无需安装应用。
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# 单独编译实际滚动驱动与共享策略，只替代按钮状态和跳转间距，避免链接整个应用。
grep -v '^import LuluBot' Apps/iOS/LuluBotiOS/ChatTranscriptScrollDriver.swift > "$work/Driver.swift"
cat >> "$work/Driver.swift" <<'SWIFT'

final class ChatScrollAwayState { var isAway = false }
enum DS {
    enum Spacing {
        // 仅显式跳转回复时使用，首次贴底不涉及。
        static let md: CGFloat = 10
    }
}
SWIFT
xcrun --sdk iphonesimulator swiftc -swift-version 6 -parse-as-library \
    -target "$(uname -m)-apple-ios26.0-simulator" \
    Sources/LuluBotCore/Support/{ReplyScrollPolicy,TranscriptScrollEngine}.swift \
    Sources/LuluBotCore/Models/PullToNewTopic.swift \
    "$work/Driver.swift" Tests/iOS/ChatTranscriptInitialScroll.swift -o "$work/test"
xcrun simctl spawn "${1:-booted}" "$work/test"
