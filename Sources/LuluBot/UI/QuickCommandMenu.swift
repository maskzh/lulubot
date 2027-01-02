import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 快捷键一览纯展示弹窗（侧栏快捷键图标 / ⌘/）

struct ShortcutsReferenceSheet: View {
    let quickEntryDisplay: String
    /// 是否安装 Rex（决定是否展示「在 Rex 中打开会话」入口）
    let rexInstalled: Bool
    /// 按父窗口动态伸缩后的 Sheet 内容尺寸
    let size: CGSize
    let onClose: () -> Void

    private var sections: [ShortcutReferenceSection] {
        KeyboardShortcutMatcher.referenceSections(quickEntryDisplay: quickEntryDisplay, rexInstalled: rexInstalled)
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: L("快捷键", "Keyboard Shortcuts"), onClose: onClose)

            ScrollView {
                VStack(alignment: .leading, spacing: DS.Spacing.xxl) {
                    ForEach(sections) { section in
                        VStack(alignment: .leading, spacing: DS.Spacing.md) {
                            Text(section.title)
                                .font(DS.Typography.sectionHeader)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, DS.Spacing.xs)

                            VStack(spacing: 0) {
                                ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
                                    HStack(spacing: DS.Spacing.xl) {
                                        Text(item.title)
                                            .font(DS.Typography.listItemTitle)
                                            .foregroundStyle(.primary)
                                        Spacer(minLength: DS.Spacing.xl)
                                        HStack(spacing: DS.Spacing.xs) {
                                            ForEach(Array(item.shortcuts.enumerated()), id: \.offset) { idx, key in
                                                if idx > 0 {
                                                    Text("/")
                                                        .font(.caption2)
                                                        .foregroundStyle(.quaternary)
                                                }
                                                ShortcutKeycap(text: key)
                                            }
                                        }
                                        .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .padding(.horizontal, DS.Spacing.xl)
                                    .padding(.vertical, DS.Spacing.md)

                                    if index < section.items.count - 1 {
                                        Divider()
                                            .padding(.leading, DS.Spacing.xl)
                                    }
                                }
                            }
                            .background(DS.Surface.subtleFill, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                        }
                    }
                }
                .padding(DS.Spacing.section)
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
        }
        .frame(width: size.width, height: size.height)
        .background(DS.Surface.pageBackground)
    }
}
