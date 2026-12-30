import AppKit
import Foundation
import LuluBotClient
import LuluBotCore
import Observation
import SwiftUI

/// 侧栏表格承载的列表模式：跨模式切换时整表 reloadData，同模式内走增量更新
enum SidebarListMode: Equatable {
    /// 对话列表
    case conversations
    /// 项目会话树
    case projects
    /// 项目独立窗口的单一项目会话列表
    case projectWindow(ProjectHomeRef)
    /// 全局搜索结果
    case search

    /// 是否为项目独立窗口单项目模式
    var isProjectWindow: Bool {
        if case .projectWindow = self { return true }
        return false
    }
}

/// 侧栏表格行（统一描述三份列表，每个 case 自带稳定行 ID）
enum SidebarRow: Hashable {
    /// 对话行
    case conversation(ConversationRef)
    /// 活跃项目父行
    case project(ProjectHomeRef)
    /// 项目下会话子行（活跃与已归档项目共用，归档状态由项目本身决定）
    case projectThread(ProjectHomeRef, String)
    /// 项目展开后暂无会话占位行
    case projectEmpty(ProjectHomeRef)
    /// 已归档分区折叠头行
    case archivedHeader
    /// 已归档项目父行
    case archivedProject(ProjectHomeRef)
    /// 搜索结果：项目分组标题
    case searchProjectsHeader
    /// 搜索结果：命中项目行
    case searchProject(ProjectHomeRef)
    /// 搜索结果：制品分组标题
    case searchArtifactsHeader
    /// 搜索结果：命中制品行
    case searchArtifact(serverId: String, id: String)
    /// 搜索结果：消息命中所属会话分组头
    case searchMessageGroup(ConversationRef)
    /// 搜索结果：消息命中行
    case searchMessageHit(ConversationRef, String)
    /// 搜索结果：等待消息结果的尾部加载行
    case searchLoading
}

/// 项目树展平输入：项目与其展开后要展示的会话 id 顺序
struct SidebarProjectBuildItem: Equatable {
    /// 项目跨服引用
    let home: ProjectHomeRef
    /// 展开状态下项目下的会话行 id（草稿 + 开放会话）
    let threadIds: [String]
}

/// 制品行跨服唯一引用
struct SidebarArtifactRef: Hashable {
    /// 所属服务器 id
    let serverId: String
    /// 制品 id
    let id: String
}

/// 搜索结果展平输入
struct SidebarSearchBuildInput: Equatable {
    /// 消息命中分组
    struct MessageGroup: Equatable {
        /// 分组所属会话引用
        let ref: ConversationRef
        /// 命中消息 id 列表
        let hitIds: [String]
    }

    /// 命中项目列表
    let projects: [ProjectHomeRef]
    /// 命中制品列表
    let artifacts: [SidebarArtifactRef]
    /// 消息命中分组列表
    let messageGroups: [MessageGroup]
    /// 对话消息搜索是否仍在等待结果
    let isAwaiting: Bool

    /// 三组结果是否全部为空
    var isEmpty: Bool {
        projects.isEmpty && artifacts.isEmpty && messageGroups.isEmpty
    }
}

/// 侧栏行序列纯函数构建（不依赖 AppState，便于单测覆盖）
enum SidebarRowBuilder {
    /// 对话列表：保持传入的跨服排序与筛选顺序
    static func conversationRows(refs: [ConversationRef]) -> [SidebarRow] {
        refs.map { .conversation($0) }
    }

    /// 项目独立窗口单一项目会话列表：直接平铺该项目的会话行
    static func projectWindowRows(home: ProjectHomeRef, threadIds: [String]) -> [SidebarRow] {
        threadIds.map { .projectThread(home, $0) }
    }

    /// 项目树展平：活跃项目及其会话子行，末尾附已归档分区
    static func projectRows(
        active: [SidebarProjectBuildItem],
        archived: [SidebarProjectBuildItem],
        collapsedActiveKeys: Set<String>,
        showsArchived: Bool,
        expandedArchivedKeys: Set<String>
    ) -> [SidebarRow] {
        var rows: [SidebarRow] = []
        for item in active {
            let home = item.home
            rows.append(.project(home))
            guard !collapsedActiveKeys.contains(home.compositeKey) else { continue }
            if item.threadIds.isEmpty {
                rows.append(.projectEmpty(home))
            } else {
                rows.append(contentsOf: item.threadIds.map { .projectThread(home, $0) })
            }
        }
        guard !archived.isEmpty else { return rows }
        rows.append(.archivedHeader)
        guard showsArchived else { return rows }
        for item in archived {
            let home = item.home
            rows.append(.archivedProject(home))
            guard expandedArchivedKeys.contains(home.compositeKey) else { continue }
            if item.threadIds.isEmpty {
                rows.append(.projectEmpty(home))
            } else {
                rows.append(contentsOf: item.threadIds.map { .projectThread(home, $0) })
            }
        }
        return rows
    }

    /// 搜索结果展平：项目、制品、消息命中三组按固定顺序排列，等待结果且已有内容时追加加载行
    static func searchRows(_ input: SidebarSearchBuildInput) -> [SidebarRow] {
        var rows: [SidebarRow] = []
        if !input.projects.isEmpty {
            rows.append(.searchProjectsHeader)
            rows.append(contentsOf: input.projects.map { .searchProject($0) })
        }
        if !input.artifacts.isEmpty {
            rows.append(.searchArtifactsHeader)
            rows.append(contentsOf: input.artifacts.map { .searchArtifact(serverId: $0.serverId, id: $0.id) })
        }
        for group in input.messageGroups {
            rows.append(.searchMessageGroup(group.ref))
            rows.append(contentsOf: group.hitIds.map { .searchMessageHit(group.ref, $0) })
        }
        if input.isAwaiting && !input.isEmpty {
            rows.append(.searchLoading)
        }
        return rows
    }
}

/// 单次表格结构更新计划：跨模式 / 清空重载整表，其余增量更新
struct SidebarTableUpdatePlan: Equatable {
    /// 是否需要整表 reloadData
    let reloads: Bool
    /// 增量更新计划（reloads 为 true 时为空）
    let diff: SidebarRowDiffPlan

    /// 是否有需要应用到表格的改动
    var isEmpty: Bool {
        !reloads && diff.isEmpty
    }
}

/// 同模式内行序列的增量更新计划（索引语义严格匹配 AppKit `NSTableView` 顺序执行：
/// 先 `removeRows`、再逐条 `moveRow(at:to:)`（坐标为前序操作后的实时索引）、最后 `insertRows`）
struct SidebarRowDiffPlan: Equatable {
    /// 一次顺序行移动（在 `removals` 与此前 `moves` 均已生效后的实时索引）
    struct Move: Equatable {
        /// 当前实时源索引
        let from: Int
        /// 当前实时目标索引
        let to: Int
    }

    /// 需要删除的旧行索引（更新前索引）
    let removals: IndexSet
    /// 需要插入的新行索引（最终状态索引）
    let insertions: IndexSet
    /// 保留行顺序重排步骤（按顺序依次执行即可把删后序列变为最终保留行顺序）
    let moves: [Move]

    /// 无任何改动
    static let empty = SidebarRowDiffPlan(removals: [], insertions: [], moves: [])

    /// 是否没有任何行变化
    var isEmpty: Bool {
        removals.isEmpty && insertions.isEmpty && moves.isEmpty
    }
}

/// 侧栏行序列差分（纯值计算）
enum SidebarRowDiff {
    /// 计算本次行序列更新计划（`allowsEmptyTransition` 为真时允许 0 ↔ N 走增量增删，供项目独立窗口首条新建 / 末条完成播动画）
    static func plan(
        from old: [SidebarRow],
        to new: [SidebarRow],
        crossMode: Bool,
        allowsEmptyTransition: Bool = false
    ) -> SidebarTableUpdatePlan {
        if crossMode {
            return SidebarTableUpdatePlan(reloads: true, diff: .empty)
        }
        if !allowsEmptyTransition && (old.isEmpty || new.isEmpty) {
            return SidebarTableUpdatePlan(reloads: true, diff: .empty)
        }
        if old == new {
            return SidebarTableUpdatePlan(reloads: false, diff: .empty)
        }
        return SidebarTableUpdatePlan(reloads: false, diff: plan(from: old, to: new))
    }

    /// 同模式内增量差量（保证顺序执行 remove → move → insert 严格将 old 变换为 new，无越界或错位）
    static func plan(from old: [SidebarRow], to new: [SidebarRow]) -> SidebarRowDiffPlan {
        let oldSet = Set(old)
        let newSet = Set(new)
        let removals = IndexSet(old.indices.filter { !newSet.contains(old[$0]) })
        let insertions = IndexSet(new.indices.filter { !oldSet.contains(new[$0]) })

        // 模拟 removeRows 后的实时数组，与目标保留行序列逐项对齐
        var working = old.filter { newSet.contains($0) }
        let targetKept = new.filter { oldSet.contains($0) }
        var moves: [SidebarRowDiffPlan.Move] = []
        if working != targetKept {
            let workingIndexByRow = Dictionary(uniqueKeysWithValues: working.enumerated().map { ($1, $0) })
            let targetOldIndices = targetKept.compactMap { workingIndexByRow[$0] }
            let stationaryPositions = longestIncreasingSubsequencePositions(targetOldIndices)
            let stationaryRows = Set(stationaryPositions.map { targetKept[$0] })
            // 仅移动不在最长递增子序列中的行；每移动一步立即更新 working，确保后续 move 索引严格有效
            for (targetIndex, row) in targetKept.enumerated() where !stationaryRows.contains(row) {
                guard let currentIndex = working.firstIndex(of: row) else { continue }
                // 目标插入位：放在 targetKept 中位于它之前且已在 working 正确位置上的前驱之后
                let destination = destinationIndex(for: row, targetIndex: targetIndex, targetKept: targetKept, working: working, currentIndex: currentIndex)
                if currentIndex != destination {
                    moves.append(.init(from: currentIndex, to: destination))
                    let element = working.remove(at: currentIndex)
                    working.insert(element, at: destination)
                }
            }
            // 兜底校验：极端序列下若仍有偏差则按目标顺序补齐最后几步移动
            if working != targetKept {
                for (targetIndex, row) in targetKept.enumerated() where working[targetIndex] != row {
                    guard let currentIndex = working.firstIndex(of: row) else { continue }
                    moves.append(.init(from: currentIndex, to: targetIndex))
                    let element = working.remove(at: currentIndex)
                    working.insert(element, at: targetIndex)
                }
            }
        }
        return SidebarRowDiffPlan(removals: removals, insertions: insertions, moves: moves)
    }

    /// 计算将当前行移动到正确相对顺序时的目标下标（在 `working.remove(at: currentIndex)` 后可合法插入）
    private static func destinationIndex(
        for _: SidebarRow,
        targetIndex: Int,
        targetKept: [SidebarRow],
        working: [SidebarRow],
        currentIndex: Int
    ) -> Int {
        // 找到 targetKept 中在 targetIndex 之后的第一个仍在原位/已归位的后继行，插入到它前面
        var remaining = working
        remaining.remove(at: currentIndex)
        if targetIndex == 0 { return 0 }
        let predecessor = targetKept[targetIndex - 1]
        if let predIndex = remaining.firstIndex(of: predecessor) {
            return predIndex + 1
        }
        return min(targetIndex, remaining.count)
    }

    /// 返回参与最长严格递增子序列的元素下标集合（贪心 + 二分）
    private static func longestIncreasingSubsequencePositions(_ values: [Int]) -> Set<Int> {
        var tails: [Int] = []
        var tailPositions: [Int] = []
        var previous = Array(repeating: -1, count: values.count)
        for (position, value) in values.enumerated() {
            var low = 0
            var high = tails.count
            while low < high {
                let mid = (low + high) / 2
                if tails[mid] < value {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            previous[position] = low > 0 ? tailPositions[low - 1] : -1
            if low == tails.count {
                tails.append(value)
                tailPositions.append(position)
            } else {
                tails[low] = value
                tailPositions[low] = position
            }
        }
        var result: Set<Int> = []
        var cursor = tailPositions.last ?? -1
        while cursor >= 0 {
            result.insert(cursor)
            cursor = previous[cursor]
        }
        return result
    }
}

/// 侧栏表格单次增量更新的动画配置（纯计算，便于单测验证）
struct SidebarTableAnimation: Equatable {
    /// 标准列表项增删动画时长（与 `DS.Motion.standard` 对齐）
    static let standardDuration: TimeInterval = 0.22
    /// 减弱动态效果时的淡入淡出时长（与 `DS.Motion.resolve` 对齐）
    static let reducedDuration: TimeInterval = 0.15
    /// 无动画
    static let none = SidebarTableAnimation(duration: 0, removal: [], insertion: [])

    /// 动画时长（0 表示无动画）
    let duration: TimeInterval
    /// 删除行动画选项
    let removal: NSTableView.AnimationOptions
    /// 插入行动画选项
    let insertion: NSTableView.AnimationOptions

    /// 是否启用动画
    var isAnimated: Bool { duration > 0 }
}

/// 侧栏表格增量更新动画策略（纯函数）：
/// - 仅项目树与项目独立窗口列表启用标准列表项动画，对话列表与搜索保持即时更新
/// - 同项目草稿转正（草稿替换为正式会话）静默原地交接，避免闪出再闪入
/// - 遵循系统「减弱动态效果」：仅淡入淡出，不做滑移与重排位移
enum SidebarRowAnimationPolicy {
    static func animation(
        mode: SidebarListMode,
        old: [SidebarRow],
        new: [SidebarRow],
        diff: SidebarRowDiffPlan,
        reduceMotion: Bool
    ) -> SidebarTableAnimation {
        guard !diff.isEmpty else { return .none }
        switch mode {
        case .conversations, .search:
            return .none
        case .projects, .projectWindow:
            break
        }
        if isDraftPromotion(old: old, new: new, diff: diff) {
            return .none
        }
        if reduceMotion {
            guard !diff.removals.isEmpty || !diff.insertions.isEmpty else { return .none }
            return SidebarTableAnimation(
                duration: SidebarTableAnimation.reducedDuration,
                removal: [.effectFade],
                insertion: [.effectFade]
            )
        }
        return SidebarTableAnimation(
            duration: SidebarTableAnimation.standardDuration,
            removal: [.effectFade, .slideUp],
            insertion: [.effectFade, .slideDown]
        )
    }

    /// 是否为同项目草稿转正（移除了草稿会话并同项目插入了等量正式会话）
    private static func isDraftPromotion(
        old: [SidebarRow],
        new: [SidebarRow],
        diff: SidebarRowDiffPlan
    ) -> Bool {
        guard !diff.removals.isEmpty, diff.removals.count == diff.insertions.count else { return false }
        var removedDraftHomes: [ProjectHomeRef] = []
        for idx in diff.removals {
            guard case .projectThread(let home, let id) = old[idx],
                  id.hasPrefix(BotThread.draftIdPrefix) else { return false }
            removedDraftHomes.append(home)
        }
        var insertedRealHomes: [ProjectHomeRef] = []
        for idx in diff.insertions {
            guard case .projectThread(let home, let id) = new[idx],
                  !id.hasPrefix(BotThread.draftIdPrefix) else { return false }
            insertedRealHomes.append(home)
        }
        return Set(removedDraftHomes) == Set(insertedRealHomes)
    }
}

/// 侧栏表格弹窗状态宿主：托管在父视图，避免放在可复用表格 cell 的 @State 中丢失
@MainActor
@Observable
final class SidebarDialogsModel {
    /// 正在展示项目信息 Sheet 的项目（nil 表示未展示）
    var projectInfoHome: ProjectHomeRef?
    /// 待重命名的会话（nil 表示未展示重命名弹窗）
    private(set) var pendingRenameThread: BotThread?
    /// 待重命名会话所属服务器 id
    private(set) var pendingRenameServerId: String?
    /// 重命名输入框文本
    var renameThreadTitle = ""

    /// 打开重命名会话弹窗并预填当前标题
    func requestRename(_ thread: BotThread, serverId: String) {
        pendingRenameThread = thread
        pendingRenameServerId = serverId
        renameThreadTitle = thread.title
    }

    /// 关闭重命名弹窗并清理临时输入
    func clearRename() {
        pendingRenameThread = nil
        pendingRenameServerId = nil
        renameThreadTitle = ""
    }
}

/// 项目树折叠状态宿主：已归档分区与项目展开状态由表格控制器与单元格共同观察
@MainActor
@Observable
final class SidebarTreeStateModel {
    /// 已归档分区是否展开
    var showsArchived = false
    /// 用户手动展开的已归档项目键（已归档项目默认折叠）
    var expandedArchivedKeys: Set<String> = []

    /// 切换某个已归档项目的展开 / 折叠
    func toggleArchived(_ home: ProjectHomeRef) {
        if expandedArchivedKeys.contains(home.compositeKey) {
            expandedArchivedKeys.remove(home.compositeKey)
        } else {
            expandedArchivedKeys.insert(home.compositeKey)
        }
    }
}
