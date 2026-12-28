import CoreGraphics
import LuluBotClient
import LuluBotCore
import Observation

/// `@` 菜单分组：按 `MentionCategory` 稳定聚合的展示区块
public struct MentionMenuSection: Identifiable, Equatable, Sendable {
    /// 分组对应分类
    public let category: MentionCategory
    /// 分组内的行（按展示顺序）
    public let rows: [MentionMenuRowModel]
    /// 是否为第一个分组（决定顶部分隔线与标题上边距）
    public let isFirst: Bool

    public var id: String { category.id }
}

/// `@` 菜单单行模型：`index` 为在扁平候选列表中的位置，与 `selectedIndex` 一一对应
public struct MentionMenuRowModel: Identifiable, Equatable, Sendable {
    /// 扁平候选列表中的位置
    public let index: Int
    /// 候选条目
    public let item: MentionItem

    public var id: String { item.id }
}

/// `@` 菜单状态模型：承载候选、分组、Bot 头像查找表与选中项。
/// 悬停与键盘移动只改自身状态，由 `MentionMenuView` 局部观察刷新，不触发外层输入区重绘或重新过滤。
@MainActor
@Observable
public final class MentionMenuModel {
    /// 当前扁平候选列表（索引与 `selectedIndex` 一致）
    public private(set) var items: [MentionItem] = []
    /// 按分类分组的展示区块
    public private(set) var sections: [MentionMenuSection] = []
    /// 条目 id（`bot:<id>`）到 Bot 的查找表，用于行内自定义头像
    public private(set) var botsByItemId: [String: Bot] = [:]
    /// 当前高亮索引；nil 表示没有可用项
    public private(set) var selectedIndex: Int?
    /// 键盘移动高亮时递增，驱动列表滚动到选中项（悬停不递增，避免边缘行抖动）
    public private(set) var scrollRevision = 0
    /// 候选集合变化时递增，驱动列表重置回顶部
    public private(set) var contentRevision = 0
    /// 面板可用最大高度（Mac 锚定浮层按输入框上方实际可用空间同步，默认设计令牌上限）
    public private(set) var availableMaxHeight: CGFloat = DS.Layout.mentionMenuMaxHeight
    /// 当前连接的远程文件管理器（渲染 Bot 自定义头像用，随连接切换同步）
    public private(set) var remoteFiles: RemoteFiles?
    /// 可用高度同步容差（pt），避免浮点抖动触发重复布局
    private static let availableHeightTolerance: CGFloat = 0.5
    /// 选中候选项的回调（由宿主注入）
    @ObservationIgnored public var onSelect: ((MentionItem) -> Void)?
    /// 上一次传入的 Bot 列表（用于判断头像映射是否需要重建）
    @ObservationIgnored private var cachedBots: [Bot] = []
    /// 更新候选时是否默认高亮首个可用项（Mac 键盘操作需要，iOS 触控面板保持无默认高亮）
    @ObservationIgnored private let selectsFirstItem: Bool

    public init(selectsFirstItem: Bool = true) {
        self.selectsFirstItem = selectsFirstItem
    }

    /// 当前高亮候选项
    public var selectedItem: MentionItem? {
        guard let selectedIndex, items.indices.contains(selectedIndex) else { return nil }
        return items[selectedIndex]
    }

    /// 更新候选与 Bot 列表：候选变化（或查询词变化要求重置）时高亮回到首个可用项并回到顶部
    public func update(items: [MentionItem], bots: [Bot], resetSelection: Bool = false) {
        let itemsChanged = items != self.items
        let botsChanged = bots != cachedBots
        if botsChanged {
            cachedBots = bots
            var lookup: [String: Bot] = Dictionary(minimumCapacity: bots.count)
            for bot in bots {
                lookup["bot:\(bot.id)"] = bot
            }
            botsByItemId = lookup
        }
        guard itemsChanged || resetSelection else { return }
        if itemsChanged {
            self.items = items
            sections = Self.makeSections(items)
        }
        contentRevision &+= 1
        selectedIndex = selectsFirstItem ? items.availableMentionIndex(from: 0, step: 1) : nil
    }

    /// 清空候选（面板收起时调用）
    public func clear() {
        guard !items.isEmpty || !sections.isEmpty || selectedIndex != nil || !botsByItemId.isEmpty else { return }
        cachedBots = []
        botsByItemId = [:]
        items = []
        sections = []
        selectedIndex = nil
        contentRevision &+= 1
    }

    /// 同步面板可用最大高度（不超过设计令牌上限）
    public func updateAvailableMaxHeight(_ height: CGFloat) {
        let next = max(0, min(DS.Layout.mentionMenuMaxHeight, height))
        guard abs(next - availableMaxHeight) > Self.availableHeightTolerance else { return }
        availableMaxHeight = next
    }

    /// 同步当前连接的远程文件管理器
    public func updateRemoteFiles(_ files: RemoteFiles) {
        guard remoteFiles !== files else { return }
        remoteFiles = files
    }

    /// 鼠标悬停高亮（禁用项不参与）
    public func hover(_ index: Int) {
        guard items.indices.contains(index), !items[index].isDisabled, selectedIndex != index else { return }
        selectedIndex = index
    }

    /// 键盘方向键移动高亮，跳过禁用项并触发滚动
    public func moveSelection(by delta: Int) {
        guard let current = selectedIndex else { return }
        guard let next = items.availableMentionIndex(from: current + delta, step: delta), next != current else { return }
        selectedIndex = next
        scrollRevision &+= 1
    }

    /// 回车 / Tab 确认当前高亮项
    public func confirmSelection() {
        guard let item = selectedItem, !item.isDisabled else { return }
        onSelect?(item)
    }

    /// 点击某条候选项（禁用项忽略）
    public func select(_ item: MentionItem) {
        guard !item.isDisabled else { return }
        onSelect?(item)
    }

    /// 按分类首次出现顺序分组，保持两层稳定遍历
    private static func makeSections(_ items: [MentionItem]) -> [MentionMenuSection] {
        var order: [MentionCategory] = []
        var grouped: [MentionCategory: [MentionMenuRowModel]] = [:]
        for (index, item) in items.enumerated() {
            if grouped[item.category] == nil {
                order.append(item.category)
            }
            grouped[item.category, default: []].append(MentionMenuRowModel(index: index, item: item))
        }
        return order.enumerated().map { position, category in
            MentionMenuSection(category: category, rows: grouped[category] ?? [], isFirst: position == 0)
        }
    }
}
