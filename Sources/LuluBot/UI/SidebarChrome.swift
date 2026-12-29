import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 侧栏排版度量（集中定义，避免散落魔法数字）
enum SidebarMetrics {
    /// 侧栏内容与顶部控件共用的水平外边距
    static let horizontalPadding: CGFloat = DS.Spacing.xl
    /// 列表滚动区水平外边距
    static let listHorizontalPadding: CGFloat = DS.Spacing.md
    /// 单行内部水平内边距
    static let rowHorizontalPadding: CGFloat = DS.Spacing.sm
    /// 单行内部垂直内边距
    static let rowVerticalPadding: CGFloat = DS.Spacing.md
    /// 单行圆角（与悬停 / 选中底同心）
    static let rowCornerRadius: CGFloat = DS.Radius.lg
    /// 侧栏列表相邻行间距：让选中块与悬停块之间留出呼吸间隙，不紧贴
    static let rowSpacing: CGFloat = DS.Spacing.xs
    /// 列表行头像 / 项目图标边长（与 iOS 列表大头像比例对齐）
    static let avatarSize: CGFloat = DS.Avatar.xl
    /// 行内 Agent 品牌小图标边长
    static let agentIconSize: CGFloat = DS.FontSize.md
    /// 侧栏底部工具按钮热区边长
    static let footerButtonSize: CGFloat = 28
    /// 搜索框高度
    static let searchFieldHeight: CGFloat = 28
    /// 分段切换器轨道内边距
    static let switcherTrackPadding: CGFloat = DS.Spacing.xxs
    /// 分段切换器单项高度
    static let switcherItemHeight: CGFloat = DS.Control.tabItemHeight
    /// 顶部新建按钮与右侧顶栏玻璃按钮一致的视觉尺寸
    static let createButtonSize: CGFloat = DS.FontSize.xl + DS.Spacing.xl
    /// 项目树父行右端折叠指示占位宽度
    static let projectTreeDisclosureWidth: CGFloat = DS.FontSize.lg
    /// 项目行与项目会话行（主窗口项目树与项目独立窗口复用）图标 / 头像边长
    static let projectTreeAvatarSize: CGFloat = DS.Avatar.lg
    /// 项目会话行（两处复用）垂直内边距
    static let projectTreeRowVerticalPadding: CGFloat = DS.Spacing.sm
    /// 项目会话行（两处复用）预览固定占位行数
    static let projectTreePreviewLineLimit = 1
    /// 列表行描述固定占位行数（避免实时动态长短变化引起行高抖动，与 iOS 保持一致）
    static let previewLineLimit = 2
    /// 搜索结果分组之间额外留白：补足表格统一行间距之外的组间距离
    static let searchGroupGap: CGFloat = DS.Spacing.xl - rowSpacing
}

/// 主窗口一级入口在侧栏里的展示文案与图标
extension MainSection {
    /// 侧栏分段切换器标题
    var sidebarTitle: String {
        switch self {
        case .chats: return L("对话", "Chats")
        case .projects: return L("项目", "Projects")
        case .artifacts: return L("制品", "Artifacts")
        }
    }

    /// 侧栏分段切换器图标
    var sidebarSymbol: String {
        switch self {
        case .chats: return "bubble.left.and.bubble.right"
        case .projects: return "folder"
        case .artifacts: return "square.grid.2x2"
        }
    }
}

/// 侧栏顶部三段入口切换器：对话 / 项目 / 制品，互切保留各自停留位点
struct SidebarSectionSwitcher: View {
    @Bindable var state: AppState

    var body: some View {
        let _ = state.clientPreferences.language
        let current = state.mainNavigation.section
        HStack(spacing: 0) {
            ForEach(MainSection.allCases, id: \.self) { section in
                let isSelected = section == current
                Button {
                    state.selectSection(section)
                } label: {
                    HStack(spacing: DS.Spacing.xs) {
                        Image(systemName: section.sidebarSymbol)
                            .font(.subheadline.weight(.semibold))
                        Text(section.sidebarTitle)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .frame(maxWidth: .infinity)
                    .frame(height: SidebarMetrics.switcherItemHeight)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                                .fill(DS.Surface.sidebarSegmentFill)
                                .overlay {
                                    RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                                        .strokeBorder(DS.Stroke.sidebarSeparator, lineWidth: DS.Stroke.thin)
                                }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(section.sidebarTitle)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(SidebarMetrics.switcherTrackPadding)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
    }
}

/// 侧栏全局搜索框（原生 NSSearchField）：⌘F 聚焦、Esc 清空，双向绑定 HomeSearchModel.query
struct SidebarSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusToken: Int

    func makeCoordinator() -> Coordinator {
        let binding = $text
        return Coordinator(onChange: { next in
            if binding.wrappedValue != next { binding.wrappedValue = next }
        }, onClear: {
            if !binding.wrappedValue.isEmpty { binding.wrappedValue = "" }
        }, initialFocusToken: focusToken)
    }

    func makeNSView(context: Context) -> SidebarSearchNSSearchField {
        let field = SidebarSearchNSSearchField()
        field.placeholderString = placeholder
        field.controlSize = .regular
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.stringValue = text
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.performSearch(_:))
        field.onEscape = { [weak coordinator = context.coordinator] in
            coordinator?.clear()
        }
        return field
    }

    func updateNSView(_ field: SidebarSearchNSSearchField, context: Context) {
        let binding = $text
        context.coordinator.onChange = { next in
            if binding.wrappedValue != next { binding.wrappedValue = next }
        }
        context.coordinator.onClear = {
            if !binding.wrappedValue.isEmpty { binding.wrappedValue = "" }
        }
        field.placeholderString = placeholder
        if field.stringValue != text {
            field.stringValue = text
        }
        guard focusToken != context.coordinator.lastFocusToken else { return }
        context.coordinator.lastFocusToken = focusToken
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
    }

    /// 搜索框代理：文本变化回写绑定、取消时清空且不传递给窗口关闭
    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var onChange: (String) -> Void
        var onClear: () -> Void
        /// 上一次已处理的聚焦触发计数
        var lastFocusToken: Int

        init(onChange: @escaping (String) -> Void, onClear: @escaping () -> Void, initialFocusToken: Int) {
            self.onChange = onChange
            self.onClear = onClear
            self.lastFocusToken = initialFocusToken
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSearchField else { return }
            onChange(field.stringValue)
        }

        @objc func performSearch(_ sender: Any?) {
            guard let field = sender as? NSSearchField else { return }
            onChange(field.stringValue)
        }

        func control(_ control: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            (control as? NSSearchField)?.stringValue = ""
            onClear()
            return true
        }

        func clear() {
            onClear()
        }
    }
}

/// 原生搜索框子类：拦截 Esc 取消事件，交给代理清空搜索词而不触发窗口关闭
final class SidebarSearchNSSearchField: NSSearchField {
    /// Esc 取消回调
    var onEscape: (() -> Void)?

    // 常量不需要主线程隔离：AppKit 在命令派发时调用
    nonisolated override func cancelOperation(_ sender: Any?) {
        MainActor.assumeIsolated { onEscape?() }
    }
}

/// 侧栏底部工具栏：左侧服务器状态 + 多服筛选，右侧快捷键与设置
struct SidebarFooter: View {
    @Bindable var state: AppState
    let onShowShortcuts: () -> Void
    let onOpenSettings: () -> Void
    let onOpenServerSettings: () -> Void

    @State private var filterMenuAnchor = NativeMenuAnchorBox()

    var body: some View {
        let _ = state.clientPreferences.language
        VStack(spacing: 0) {
            Rectangle()
                .fill(DS.Stroke.sidebarSeparator)
                .frame(height: DS.Stroke.thin)
            HStack(spacing: DS.Spacing.xs) {
                serverStatusButton
                if state.isMultiServer {
                    filterButton
                }
                Spacer(minLength: DS.Spacing.xs)
                footerIconButton(
                    symbol: "keyboard",
                    label: L("快捷键", "Shortcuts"),
                    help: L("快捷键 (⌘/)", "Shortcuts (⌘/)"),
                    action: onShowShortcuts
                )
                footerIconButton(
                    symbol: "gearshape",
                    label: L("应用设置", "Settings"),
                    help: L("应用设置 (⌘,)", "Settings (⌘,)"),
                    action: onOpenSettings
                )
            }
            .padding(.horizontal, SidebarMetrics.horizontalPadding)
            .padding(.vertical, DS.Spacing.sm)
        }
    }

    /// 服务器状态按钮：显示当前服务器图标与连接状态角标，点击打开设置 › 服务端
    private var serverStatusButton: some View {
        let status = displayedServerStatus
        return Button(action: onOpenServerSettings) {
            SidebarServerStatusIcon(icon: status.icon, status: status.status)
                .frame(width: SidebarMetrics.footerButtonSize, height: SidebarMetrics.footerButtonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverIconButton()
        .accessibilityLabel("\(status.title) · \(status.status.title)")
        .help("\(status.title) · \(status.status.title)")
    }

    private var displayedServerStatus: (icon: ServerIcon, status: SidebarConnectionStatus, title: String) {
        let connections = state.sortedConnections
        if let activeId = state.activeServerFilterId,
           let connection = state.pool.connection(for: activeId) {
            return (
                state.serverIcon(for: activeId),
                SidebarConnectionStatus.resolve(connection),
                state.serverTitle(for: activeId)
            )
        }
        if connections.count == 1, let connection = connections.first {
            return (
                state.serverIcon(for: connection.id),
                SidebarConnectionStatus.resolve(connection),
                state.serverTitle(for: connection.id)
            )
        }
        return (.cloud, SidebarConnectionStatus.aggregate(connections), L("服务器", "Servers"))
    }

    /// 多服筛选按钮：弹出服务器筛选菜单联动共享 homeFilter，激活态品牌色
    private var filterButton: some View {
        let isActive = state.activeServerFilterId != nil
        return Button {
            NativeMenuPresenter.present(filterMenu(), from: filterMenuAnchor, placement: .aboveLeading)
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.callout.weight(.medium))
                .foregroundStyle(isActive ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.secondary))
                .frame(width: SidebarMetrics.footerButtonSize, height: SidebarMetrics.footerButtonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverIconButton()
        .nativeMenuAnchor(filterMenuAnchor)
        .accessibilityLabel(L("筛选服务器", "Filter Servers"))
        .help(L("筛选服务器", "Filter Servers"))
    }

    private func filterMenu() -> MenuModel {
        let connections = state.sortedConnections
        let selected = state.activeServerFilterId
        var elements: [MenuElement] = [
            .action(
                title: L("全部", "All"),
                icon: .systemImage(ServerIcon.cloud.symbolName),
                isChecked: selected == nil
            ) {
                state.setServerFilter(nil)
            }
        ]
        for connection in connections {
            elements.append(.action(
                title: state.serverTitle(for: connection.id),
                icon: .systemImage(state.serverIcon(for: connection.id).symbolName),
                isChecked: selected == connection.id
            ) {
                state.setServerFilter(connection.id)
            })
        }
        return MenuModel(elements: elements)
    }

    private func footerIconButton(
        symbol: String,
        label: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: SidebarMetrics.footerButtonSize, height: SidebarMetrics.footerButtonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverIconButton()
        .accessibilityLabel(label)
        .help(help)
    }
}

/// 侧栏服务器连接状态（图标角标与无障碍文案）
enum SidebarConnectionStatus {
    case connected
    case connecting
    case disconnected
    case rejected

    /// 状态圆点颜色
    var color: Color {
        switch self {
        case .connected: return .green
        case .connecting: return .gray
        case .disconnected: return .orange
        case .rejected: return .red
        }
    }

    /// 状态文案
    var title: String {
        switch self {
        case .connected: return L("已连接", "Connected")
        case .connecting: return L("连接中", "Connecting")
        case .disconnected: return L("已断开", "Disconnected")
        case .rejected: return L("被拒绝", "Refused")
        }
    }

    /// 单台连接的连接状态
    @MainActor
    static func resolve(_ connection: MacConnection) -> SidebarConnectionStatus {
        let session = connection.session
        if session.remoteRejection != nil { return .rejected }
        if connection.isConnected { return .connected }
        if session.isRemote, session.remoteConnected == false { return .disconnected }
        return .connecting
    }

    /// 多台连接汇总状态：任一台被拒绝 > 全部已连接 > 任一台断开 > 连接中
    @MainActor
    static func aggregate(_ connections: [MacConnection]) -> SidebarConnectionStatus {
        if connections.isEmpty { return .connecting }
        if connections.contains(where: { $0.session.remoteRejection != nil }) { return .rejected }
        if connections.allSatisfy({ $0.isConnected }) { return .connected }
        if connections.contains(where: { $0.session.isRemote && $0.session.remoteConnected == false }) {
            return .disconnected
        }
        return .connecting
    }
}

/// 侧栏底部服务器状态图标：服务器图标 + 右下角连接状态圆点
struct SidebarServerStatusIcon: View {
    let icon: ServerIcon
    let status: SidebarConnectionStatus

    var body: some View {
        Image(systemName: icon.symbolName)
            .font(.system(size: DS.FontSize.lg, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: DS.Avatar.sm, height: DS.Avatar.sm)
            .overlay(alignment: .bottomTrailing) {
                Circle()
                    .fill(status.color)
                    .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                    .overlay {
                        Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: DS.Stroke.hairline)
                    }
                    .offset(x: DS.Spacing.xxs, y: DS.Spacing.xxs)
            }
    }
}
