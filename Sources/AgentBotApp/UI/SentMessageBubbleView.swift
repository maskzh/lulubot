import AppKit
import AgentBotCore
import SwiftUI

/// 用户已发送消息气泡（与输入框 1:1 对齐的纯 SwiftUI 内联微胶囊：悬停提示详情，点按交由系统 Quick Look / 浏览器打开）
struct UserMessageView: View, Equatable {
    let prompt: String
    let segments: [MessageSegment]?
    let date: Date
    var language: ResolvedLanguage = L10n.resolved
    var onMissingFile: (String) -> Void = { _ in }

    static let bubbleRadius: CGFloat = DS.Radius.bubble
    private static let leadingInset: CGFloat = 80

    nonisolated static func == (lhs: UserMessageView, rhs: UserMessageView) -> Bool {
        lhs.prompt == rhs.prompt
            && lhs.segments == rhs.segments
            && lhs.date == rhs.date
            && lhs.language == rhs.language
    }

    private var effectiveSegments: [MessageSegment] {
        if let segments, segments.hasContent { return segments }
        return prompt.isEmpty ? [] : [.text(prompt)]
    }

    var body: some View {
        let resolved = effectiveSegments
        if resolved.hasContent {
            SentMessageContentView(segments: resolved, onMissingFile: onMissingFile)
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(
                    BrandTheme.userBubbleFill,
                    in: RoundedRectangle(cornerRadius: Self.bubbleRadius, style: .continuous)
                )
                .hairlineBorder(cornerRadius: Self.bubbleRadius, color: BrandTheme.userBubbleBorder)
                .help(date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(L10n.locale)))
                .contextMenu {
                    Button(L("拷贝", "Copy"), systemImage: "doc.on.doc") { copyToPasteboard(resolved.plainText) }
                }
                .padding(.leading, Self.leadingInset)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

/// 纯 SwiftUI 段落渲染：按显式换行拆行，行内由 `FlowLayout` 混排微胶囊与正文，零 AppKit 层级穿透
private struct SentMessageContentView: View {
    let segments: [MessageSegment]
    let onMissingFile: (String) -> Void

    private enum LineItem: Identifiable {
        case text(id: String, value: String)
        case token(InlineToken)

        var id: String {
            switch self {
            case .text(let id, _): return id
            case .token(let t): return "tok-\(t.id)"
            }
        }
    }

    private var lines: [[LineItem]] {
        var result: [[LineItem]] = [[]]
        var textCounter = 0

        func appendText(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            result[result.count - 1].append(.text(id: "txt-\(textCounter)", value: trimmed))
            textCounter += 1
        }

        for segment in segments {
            switch segment {
            case .token(let token):
                result[result.count - 1].append(.token(token))
            case .text(let s):
                let parts = s.split(separator: "\n", omittingEmptySubsequences: false)
                for (idx, part) in parts.enumerated() {
                    if idx > 0 { result.append([]) }
                    appendText(String(part))
                }
            }
        }
        return result.filter { !$0.isEmpty }
    }

    var body: some View {
        let parsedLines = lines
        if segments.inlineTokens.isEmpty {
            Text(segments.plainText)
                .foregroundStyle(.primary)
                .lineSpacing(3)
                .textSelection(.enabled)
        } else {
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                ForEach(Array(parsedLines.enumerated()), id: \.offset) { _, items in
                    if items.count == 1, case .text(_, let value) = items[0] {
                        Text(value)
                            .foregroundStyle(.primary)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                    } else {
                        FlowLayout(horizontalSpacing: 5, verticalSpacing: DS.Spacing.sm) {
                            ForEach(items) { item in
                                switch item {
                                case .token(let token):
                                    SentInlinePillView(token: token, onMissingFile: onMissingFile)
                                case .text(_, let value):
                                    Text(value)
                                        .foregroundStyle(.primary)
                                        .lineSpacing(3)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// 已发送气泡内的单个原子微胶囊：与输入框 1:1 视觉一致；点击附件调用 macOS 官方 Quick Look（QLPreviewPanel），链接交由默认浏览器打开
private struct SentInlinePillView: View {
    let token: InlineToken
    let onMissingFile: (String) -> Void

    @State private var isHoveringPill = false

    private var tint: Color {
        DS.SemanticColor.color(for: token.kind)
    }

    private var rawURL: URL? {
        token.openURL
    }

    private var isReachableURL: Bool {
        guard let url = rawURL else { return false }
        return token.kind == .url || FileManager.default.fileExists(atPath: url.path)
    }

    var body: some View {
        Group {
            if let url = rawURL {
                Button {
                    if isReachableURL {
                        QuickLookPresenter.shared.preview(url: url)
                    } else {
                        onMissingFile(token.title)
                    }
                } label: {
                    pillBody
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
            } else {
                pillBody
            }
        }
        .onHover { isHoveringPill = $0 }
        .help(rawURL != nil && !isReachableURL ? L("原文件已移动或删除", "Original file was moved or deleted") : (token.detail ?? token.title))
        .contextMenu {
            if let url = rawURL {
                if url.isFileURL, isReachableURL {
                    Button(L("快速查看", "Quick Look"), systemImage: "eye") {
                        QuickLookPresenter.shared.preview(url: url)
                    }
                    Button(L("在默认应用中打开", "Open in Default App"), systemImage: "arrow.up.forward.square") {
                        NSWorkspace.shared.open(url)
                    }
                    Button(L("在访达中显示", "Reveal in Finder"), systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                } else if !url.isFileURL {
                    Button(L("在浏览器中打开", "Open in Browser"), systemImage: "safari") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Button(L("拷贝路径", "Copy Path"), systemImage: "doc.on.doc") {
                    copyToPasteboard(url.isFileURL ? url.path : url.absoluteString)
                }
            }
        }
    }

    private var pillBody: some View {
        HStack(spacing: DS.Spacing.xs) {
            Image(systemName: token.symbol)
                .font(.caption2.weight(.semibold))
            Text(token.title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: 216)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tint.opacity(isHoveringPill && rawURL != nil ? 0.22 : 0.15), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(tint.opacity(0.32), lineWidth: DS.Stroke.hairline)
        }
        .contentShape(Capsule())
    }
}
