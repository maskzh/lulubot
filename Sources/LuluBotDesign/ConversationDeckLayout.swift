import CoreGraphics
import SwiftUI
import Synchronization

/// 会话保活栈中各会话最近一次布局尺寸缓存（线程安全，跨布局刷新持久保存隐藏会话的冻结尺寸）
public final class ConversationDeckSizeCache: Sendable {
    private let sizes = Mutex<[String: CGSize]>([:])

    public init() {}

    /// 查询指定会话已记录的布局尺寸
    public func size(for id: String) -> CGSize? {
        sizes.withLock { $0[id] }
    }

    /// 计算会话在本次布局中应使用的目标尺寸：
    /// - 活跃会话始终同步为当前容器尺寸并刷新缓存
    /// - 隐藏会话复用已缓存的冻结尺寸（仅首次无缓存时记录有效容器尺寸），窗口实时缩放时零重排
    public func resolveSize(for id: String, isActive: Bool, containerSize: CGSize) -> CGSize {
        let isValidSize = containerSize.width > 0 && containerSize.height > 0
        return sizes.withLock { storage in
            if isActive {
                if isValidSize {
                    storage[id] = containerSize
                }
                return containerSize
            }
            if let frozen = storage[id] {
                return frozen
            }
            if isValidSize {
                storage[id] = containerSize
            }
            return containerSize
        }
    }

    /// 清理已淘汰或已删除会话的冻结尺寸记录
    public func remove(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        sizes.withLock { storage in
            for id in ids {
                storage.removeValue(forKey: id)
            }
        }
    }
}

/// 标记保活栈子视图所属会话 ID 的布局键
private struct ConversationDeckItemIdKey: LayoutValueKey {
    /// 未显式绑定会话 ID 时的默认值
    static let defaultValue: String = ""
}

public extension View {
    /// 为 `ConversationDeckLayout` 中的会话子视图绑定稳定会话 ID
    func conversationDeckItem(id: String) -> some View {
        layoutValue(key: ConversationDeckItemIdKey.self, value: id)
    }
}

/// 多会话保活栈布局：窗口实时缩放时只将最新尺寸传递给当前活跃会话，
/// 隐藏会话保持上次冻结尺寸不变，避免后台 `List` / `NSTableView` 同步重排；切换激活时一次性同步至当前容器尺寸。
public struct ConversationDeckLayout: Layout {
    public let activeId: String
    public let sizeCache: ConversationDeckSizeCache

    public init(activeId: String, sizeCache: ConversationDeckSizeCache) {
        self.activeId = activeId
        self.sizeCache = sizeCache
    }

    public func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    public func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let containerSize = bounds.size
        for subview in subviews {
            let id = subview[ConversationDeckItemIdKey.self]
            let targetSize = sizeCache.resolveSize(
                for: id,
                isActive: id == activeId,
                containerSize: containerSize
            )
            subview.place(
                at: bounds.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(targetSize)
            )
        }
    }
}
