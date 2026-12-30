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
    /// 侧栏列表顶部滚动留白：与水平外边距一致，静止保持呼吸感、滚动时内容可直抵三入口 / 搜索框下缘
    static let listTopInset: CGFloat = DS.Spacing.xl
    /// 单行内部水平内边距
    static let rowHorizontalPadding: CGFloat = DS.Spacing.sm
    /// 单行内部垂直内边距
    static let rowVerticalPadding: CGFloat = DS.Spacing.md
    /// 单行圆角（与悬停 / 选中底同心）
    static let rowCornerRadius: CGFloat = DS.Radius.lg
    /// 侧栏列表相邻行间距：让选中块与悬停块之间留出呼吸间隙，不紧贴
    static let rowSpacing: CGFloat = DS.Spacing.xs
    /// 侧栏搜索项目 / 制品列表行图标边长（`DS.Avatar.xl` = Mac 36pt）
    static let avatarSize: CGFloat = DS.Avatar.xl
    /// 侧栏 Bot 对话列表行头像边长（`DS.Avatar.chatList` = Mac 39pt，与 iOS 首页 48pt 严格保持 3.00× 等比）
    static let chatListAvatarSize: CGFloat = DS.Avatar.chatList
    /// 行内 Agent 品牌小图标边长
    static let agentIconSize: CGFloat = DS.FontSize.md
    /// 侧栏底部工具按钮热区边长
    static let footerButtonSize: CGFloat = 28
    /// 侧栏底部服务器状态图标容器边长（与右侧图标字号相称，并给状态圆点留出热区内余量）
    static let footerStatusIconSize: CGFloat = DS.FontSize.xl
    /// 侧栏底部服务器状态圆点直径（小于输入态圆点，避免盖住服务器图标）
    static let footerStatusDotSize: CGFloat = DS.Spacing.sm
    /// 侧栏底部服务器状态圆点相对图标容器右下角的偏移
    static let footerStatusDotOffset: CGFloat = DS.Spacing.xxs
    /// 搜索框高度
    static let searchFieldHeight: CGFloat = 28
    /// 分段切换器轨道内边距
    static let switcherTrackPadding: CGFloat = DS.Spacing.xxs
    /// 分段切换器单项高度
    static let switcherItemHeight: CGFloat = DS.Control.tabItemHeight
    /// 分段切换器右上角未读角标水平偏移（略贴近分段右上角，不侵入相邻分段文字）
    static let switcherBadgeOffsetX: CGFloat = DS.Spacing.xxs
    /// 分段切换器右上角未读角标垂直偏移（骑跨分段上沿，不遮挡居中图标与标题）
    static let switcherBadgeOffsetY: CGFloat = -DS.Spacing.sm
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
    /// 项目会话行悬停右侧「完成」钩号按钮热区边长
    static let completeActionButtonSize: CGFloat = 28
    /// 项目会话行悬停右侧「完成」按钮的完全留白遮罩宽度（覆盖按钮与右内边距，避免文字重叠）
    static let completeActionReservedWidth: CGFloat = completeActionButtonSize + rowHorizontalPadding
    /// 项目会话行悬停右侧「完成」按钮左侧的渐隐过渡宽度（参考飞书悬停渐隐效果）
    static let completeActionFadeWidth: CGFloat = DS.Spacing.xxl
    /// 列表行描述固定占位行数（避免实时动态长短变化引起行高抖动，与 iOS 保持一致）
    static let previewLineLimit = 2
    /// 搜索结果分组之间额外留白：补足表格统一行间距之外的组间距离
    static let searchGroupGap: CGFloat = DS.Spacing.xl - rowSpacing
    /// 悬浮顶部控件总高度：红绿灯同行按钮 + 分段切换器，展开搜索时再计入搜索框高度与上间距
    static func floatingHeaderHeight(showsSearch: Bool) -> CGFloat {
        let headerHeight = WindowLayout.sidebarHeaderHeight + DS.Spacing.md + switcherItemHeight + switcherTrackPadding * 2
        let searchHeight = showsSearch ? DS.Spacing.md + searchFieldHeight : 0
        return headerHeight + searchHeight
    }
    /// 列表首行顶部内边距：悬浮顶部控件高度 + 列表顶部留白（静止时首行紧贴顶部控件下方）
    static func listContentTopInset(showsSearch: Bool) -> CGFloat {
        floatingHeaderHeight(showsSearch: showsSearch) + listTopInset
    }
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
                let unreadCount = state.sectionUnreadCount(for: section)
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
                    .overlay(alignment: .topTrailing) {
                        if unreadCount > 0 {
                            UnreadCountBadge(count: unreadCount)
                                .offset(x: SidebarMetrics.switcherBadgeOffsetX, y: SidebarMetrics.switcherBadgeOffsetY)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // 带未读角标的分段抬高层级，避免相邻分段选中底色遮挡右上角微探出的角标
                .zIndex(unreadCount > 0 ? 1 : 0)
                .accessibilityLabel(section.sidebarTitle)
                .accessibilityValue(
                    unreadCount > 0
                        ? L("\(UnreadCountBadge.label(for: unreadCount)) 条未读消息", "\(UnreadCountBadge.label(for: unreadCount)) unread messages")
                        : ""
                )
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(SidebarMetrics.switcherTrackPadding)
        .background(DS.Surface.sidebarSegmentTrackFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
    }
}

/// 侧栏搜索显隐状态机产出的视图副作用
enum SidebarSearchEffect: Equatable {
    /// 展开并聚焦搜索框
    case presentAndFocus
    /// 清空搜索词并保持展开
    case clearQuery
    /// 收起并清空搜索词
    case dismissAndClear
    /// 收起搜索框
    case dismiss
}

/// 侧栏搜索按需展示状态机（纯逻辑，视图层据此执行聚焦 / 清空等副作用）
struct SidebarSearchPresentation: Equatable {
    /// 用户主动展开标记，与搜索词非空共同决定搜索框是否可见
    private(set) var isPresented = false

    /// 搜索框是否可见：主动展开或搜索词非空（调试路由直接写入 query 时也可见）
    func isVisible(query: String) -> Bool {
        isPresented || !query.isEmpty
    }

    /// 点击顶部搜索按钮：收起态展开聚焦，展开态收起并清空搜索词
    mutating func toggle(query: String) -> SidebarSearchEffect {
        if isVisible(query: query) {
            isPresented = false
            return query.isEmpty ? .dismiss : .dismissAndClear
        }
        isPresented = true
        return .presentAndFocus
    }

    /// ⌘F 快捷键：展开并聚焦搜索框
    mutating func focusShortcut() -> SidebarSearchEffect {
        isPresented = true
        return .presentAndFocus
    }

    /// 搜索框内按 Esc：有搜索词只清空并保持展开，空搜索词则收起
    mutating func escape(query: String) -> SidebarSearchEffect {
        if query.isEmpty {
            isPresented = false
            return .dismiss
        }
        isPresented = true
        return .clearQuery
    }

    /// 切换顶部入口：搜索词为空时收起搜索框，有搜索词时不打断
    mutating func sectionChanged(query: String) {
        guard query.isEmpty else { return }
        isPresented = false
    }
}

/// 侧栏全局搜索框（原生 NSSearchField）：⌘F 聚焦、Esc 清空，双向绑定 HomeSearchModel.query
struct SidebarSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusToken: Int
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        let binding = $text
        return Coordinator(onChange: { next in
            if binding.wrappedValue != next { binding.wrappedValue = next }
        }, onEscape: onEscape, initialFocusToken: focusToken)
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
            coordinator?.handleEscape()
        }
        // 条件渲染后首次挂载立即聚焦，避免首次点击或首次 ⌘F 丢失焦点
        field.pendingFocus = true
        DispatchQueue.main.async { [weak field] in
            field?.focusIfPending()
        }
        return field
    }

    func updateNSView(_ field: SidebarSearchNSSearchField, context: Context) {
        let binding = $text
        context.coordinator.onChange = { next in
            if binding.wrappedValue != next { binding.wrappedValue = next }
        }
        context.coordinator.onEscape = onEscape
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

    static func dismantleNSView(_ field: SidebarSearchNSSearchField, coordinator _: Coordinator) {
        field.releaseFirstResponder()
    }

    /// 搜索框代理：文本变化回写绑定、Esc 交给展示状态机
    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var onChange: (String) -> Void
        var onEscape: () -> Void
        /// 上一次已处理的聚焦触发计数
        var lastFocusToken: Int

        init(onChange: @escaping (String) -> Void, onEscape: @escaping () -> Void, initialFocusToken: Int) {
            self.onChange = onChange
            self.onEscape = onEscape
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
            handleEscape()
            return true
        }

        func handleEscape() {
            onEscape()
        }
    }
}

/// 原生搜索框子类：拦截 Esc 取消事件，延迟挂载聚焦并在移出窗口时归还第一响应者
final class SidebarSearchNSSearchField: NSSearchField {
    /// Esc 取消回调
    var onEscape: (() -> Void)?
    /// 挂载时窗口尚未就绪则在进入窗口后补做聚焦
    var pendingFocus = false

    // 常量不需要主线程隔离：AppKit 在命令派发时调用
    nonisolated override func cancelOperation(_ sender: Any?) {
        MainActor.assumeIsolated { onEscape?() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusIfPending()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            releaseFirstResponder()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    /// 首次挂载且窗口就绪时取得第一响应者
    func focusIfPending() {
        guard pendingFocus, let window else { return }
        pendingFocus = false
        window.makeFirstResponder(self)
    }

    /// 搜索框或其字段编辑器持有焦点时归还给窗口
    func releaseFirstResponder() {
        guard let window else { return }
        let editor = currentEditor()
        if window.firstResponder === self || (editor != nil && window.firstResponder === editor) {
            window.makeFirstResponder(nil)
        }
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
            .font(.callout.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(width: SidebarMetrics.footerStatusIconSize, height: SidebarMetrics.footerStatusIconSize)
            .overlay(alignment: .bottomTrailing) {
                Circle()
                    .fill(status.color)
                    .frame(width: SidebarMetrics.footerStatusDotSize, height: SidebarMetrics.footerStatusDotSize)
                    .overlay {
                        Circle().strokeBorder(DS.Surface.sidebarBackground, lineWidth: DS.Stroke.hairline)
                    }
                    .offset(x: SidebarMetrics.footerStatusDotOffset, y: SidebarMetrics.footerStatusDotOffset)
            }
    }
}
