#if os(macOS)
import AppKit
import Foundation
import LuluBotCore
@testable import LuluBotDesign
import SwiftUI
import Testing

@MainActor
@Suite("Mac Bot 详情弹框「内置能力」折叠展开稳定性")
struct BotToolGroupsDisclosureLayoutTests {
    /// 仓库根目录（用于回归校验 Mac 弹框源码契约）
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// BotInfoPopover 的内容内边距（与 BotSettingsView 保持一致）
    private static let popoverContentPadding: CGFloat = 18

    /// 在与 BotInfoPopover 等效的固定宽度、左上锚定容器中测量离屏拟合尺寸
    private func measurePopoverFittingSize(bot: Bot, isExpanded: Bool) -> CGSize {
        let host = NSHostingView(
            rootView: BotToolGroupsDisclosureView(
                bot: bot,
                isExpanded: .constant(isExpanded),
                onToggleGroup: { _, _ in }
            )
            .padding(Self.popoverContentPadding)
            .frame(width: DS.Layout.botInfoPopoverWidth, alignment: .topLeading)
        )
        host.frame = NSRect(x: 0, y: 0, width: DS.Layout.botInfoPopoverWidth, height: 600)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    @Test("折叠与展开态弹框宽度严格零漂移，且往返切换尺寸 100% 可重复")
    func collapsedAndExpandedKeepExactPopoverWidth() {
        let bot = Bot(id: "bot-tools-layout", name: "测试助手", agentId: "codex", workspacePath: "/tmp/bot-tools-layout")

        let collapsedFirst = measurePopoverFittingSize(bot: bot, isExpanded: false)
        let expandedFirst = measurePopoverFittingSize(bot: bot, isExpanded: true)
        let collapsedSecond = measurePopoverFittingSize(bot: bot, isExpanded: false)
        let expandedSecond = measurePopoverFittingSize(bot: bot, isExpanded: true)

        #expect(collapsedFirst.width == DS.Layout.botInfoPopoverWidth)
        #expect(expandedFirst.width == DS.Layout.botInfoPopoverWidth)
        #expect(expandedFirst.height > collapsedFirst.height, "展开态高度应大于折叠态")
        #expect(collapsedSecond == collapsedFirst, "折叠态往返尺寸不应漂移")
        #expect(expandedSecond == expandedFirst, "展开态往返尺寸不应漂移")
    }

    @Test("切换不同已启用能力数量（0/N、半数、全开）时，折叠与展开态宽高均保持恒定")
    func varyingEnabledCountsKeepStableSize() {
        let allEnabled = Bot(id: "bot-all", name: "全开", agentId: "codex", workspacePath: "/tmp/bot-all", disabledToolGroups: [])
        var halfEnabled = allEnabled
        for group in BotToolGroup.optionalGroups.prefix(3) {
            halfEnabled = halfEnabled.togglingToolGroup(group, enabled: false)
        }
        var noneEnabled = allEnabled
        for group in BotToolGroup.optionalGroups {
            noneEnabled = noneEnabled.togglingToolGroup(group, enabled: false)
        }

        let collapsedAll = measurePopoverFittingSize(bot: allEnabled, isExpanded: false)
        let collapsedHalf = measurePopoverFittingSize(bot: halfEnabled, isExpanded: false)
        let collapsedNone = measurePopoverFittingSize(bot: noneEnabled, isExpanded: false)

        #expect(collapsedAll == collapsedHalf)
        #expect(collapsedAll == collapsedNone)

        let expandedAll = measurePopoverFittingSize(bot: allEnabled, isExpanded: true)
        let expandedHalf = measurePopoverFittingSize(bot: halfEnabled, isExpanded: true)
        let expandedNone = measurePopoverFittingSize(bot: noneEnabled, isExpanded: true)

        #expect(expandedAll == expandedHalf)
        #expect(expandedAll == expandedNone)
    }

    @Test("在 NSPopover 内的「内置能力」折叠区块禁止使用与窗口 resize 冲突的 withAnimation/transition，且弹框锚定 topLeading")
    func popoverDisclosureAvoidsConflictingAnimationAndAnchorsTopLeading() throws {
        let sectionURL = Self.repoRoot.appendingPathComponent("Sources/LuluBot/UI/BotToolGroupsSectionView.swift")
        let disclosureURL = Self.repoRoot.appendingPathComponent("Sources/LuluBotDesign/BotToolGroupsDisclosureView.swift")
        let popoverURL = Self.repoRoot.appendingPathComponent("Sources/LuluBot/UI/BotSettingsView.swift")

        let sectionCode = try nonCommentLines(at: sectionURL)
        let disclosureCode = try nonCommentLines(at: disclosureURL)
        let popoverCode = try nonCommentLines(at: popoverURL)

        #expect(!sectionCode.contains("withAnimation"), "NSPopover 内折叠切换不应使用 withAnimation，否则会与弹窗窗口 resize 打架导致抖动")
        #expect(!disclosureCode.contains("withAnimation"), "折叠视图不应使用 withAnimation")
        #expect(!sectionCode.contains(".transition("), "折叠视图不应叠加 .transition 导致收起时鬼影挤压")
        #expect(!disclosureCode.contains(".transition("), "折叠视图不应叠加 .transition 导致收起时鬼影挤压")
        #expect(
            popoverCode.contains(".frame(width: DS.Layout.botInfoPopoverWidth, alignment: .topLeading)"),
            "BotInfoPopover 应锁定固定宽度并锚定 .topLeading，防止高度切换瞬间默认居中对齐引发跳动"
        )
    }

    /// 过滤单行注释后拼接代码，避免注释里提到关键字引起误判
    private func nonCommentLines(at url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
#endif
