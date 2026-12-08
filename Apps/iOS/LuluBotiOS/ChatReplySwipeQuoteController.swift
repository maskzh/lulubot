import LuluBotCore
import LuluBotDesign
import UIKit

/// iOS 整条消息联动右滑引用手势控制器（Bot 回复与用户消息共用）：
/// - 替代单 cell 的系统 swipe action，拖拽时同步平移同引用分组 ID 的所有可见 cell
/// - 避开左边缘系统返回手势与代码块/表格等嵌套横向滚动，松手弹簧回弹，达标即一步触发引用
@MainActor
final class ChatReplySwipeQuoteController: NSObject, UIGestureRecognizerDelegate {
    /// 引用徽章初始缩放比例（随拉动进度放大至 1.0）
    private static let badgeMinScale: CGFloat = 0.65
    /// 徽章完全显现时中心距屏幕左缘的基准水平偏移（pt）
    private static let badgeRestingLeadingOffset: CGFloat = DS.Spacing.md + DS.Control.jumpToBottomSize / 2
    /// 徽章随拖拽略微跟进的最大水平偏移（pt）
    private static let badgeFollowOffset: CGFloat = DS.Spacing.sm
    /// 松手弹簧回弹时长（秒）
    private static let settleDuration: TimeInterval = 0.34
    /// 松手弹簧回弹阻尼系数
    private static let settleDamping: CGFloat = 0.78
    /// 徽章显隐临界进度（低于此值隐藏避免极小位移闪烁）
    private static let badgeVisibilityEpsilon: CGFloat = 0.01

    private weak var collectionView: UICollectionView?
    private let resolveQuoteId: (IndexPath) -> String?
    private let onTriggerQuote: (String) -> Void

    private lazy var panGesture: UIPanGestureRecognizer = {
        let gesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        gesture.delegate = self
        gesture.maximumNumberOfTouches = 1
        return gesture
    }()

    private let impactFeedback = UIImpactFeedbackGenerator(style: .medium)
    private let indicatorBadge = ReplySwipeQuoteBadgeView()

    /// 当前正在右滑联动的消息引用分组 ID
    private(set) var activeQuoteId: String?
    /// `shouldBegin` 通过但尚未进入 `.began` 时的候选引用分组 ID
    private var pendingQuoteId: String?
    /// 当前或最近被施加平移的 cell（弱引用表，防止复用或释放导致强持有泄漏）
    private var translatedCells = NSHashTable<UICollectionViewCell>.weakObjects()
    private var hasCrossedThreshold = false
    private var currentDampedX: CGFloat = 0

    init(
        resolveQuoteId: @escaping (IndexPath) -> String?,
        onTriggerQuote: @escaping (String) -> Void
    ) {
        self.resolveQuoteId = resolveQuoteId
        self.onTriggerQuote = onTriggerQuote
        super.init()
    }

    func attach(to collectionView: UICollectionView) {
        self.collectionView = collectionView
        collectionView.addGestureRecognizer(panGesture)
        if indicatorBadge.superview !== collectionView {
            indicatorBadge.isHidden = true
            indicatorBadge.alpha = 0
            indicatorBadge.isUserInteractionEnabled = false
            collectionView.insertSubview(indicatorBadge, at: 0)
        }
    }

    /// 列表刷新或页面离开时立即归位所有联动 cell 与徽章，杜绝残影
    func cancelActiveSwipe() {
        if panGesture.state == .began || panGesture.state == .changed {
            panGesture.isEnabled = false
            panGesture.isEnabled = true
        }
        resetStateImmediately()
    }

    /// 供 cell 离开屏幕或复用配置前兜底复位
    func resetCellIfNeeded(_ cell: UICollectionViewCell, quoteId: String?) {
        if activeQuoteId == nil || quoteId != activeQuoteId {
            if cell.transform != .identity {
                cell.transform = .identity
            }
            translatedCells.remove(cell)
        }
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === panGesture,
              let collectionView,
              !collectionView.isDragging,
              !collectionView.isDecelerating else {
            return false
        }

        let startX = panGesture.location(in: collectionView.superview ?? collectionView).x
        let velocity = panGesture.velocity(in: collectionView)
        guard ReplySwipeQuotePolicy.shouldBegin(
            startX: startX,
            velocityX: velocity.x,
            velocityY: velocity.y
        ) else {
            return false
        }

        let location = panGesture.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: location),
              let quoteId = resolveQuoteId(indexPath) else {
            return false
        }

        if shouldDeferToNestedHorizontalScroll(at: location, in: collectionView) {
            return false
        }

        pendingQuoteId = quoteId
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // 系统左边缘返回手势永远优先
        otherGestureRecognizer is UIScreenEdgePanGestureRecognizer
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    // MARK: - 手势处理

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let collectionView else {
            resetStateImmediately()
            return
        }

        switch gesture.state {
        case .began:
            activeQuoteId = pendingQuoteId
            pendingQuoteId = nil
            hasCrossedThreshold = false
            currentDampedX = 0
            impactFeedback.prepare()
            indicatorBadge.setTriggered(false, animated: false)
            updateSwipe(rawTranslationX: gesture.translation(in: collectionView).x, in: collectionView)

        case .changed:
            updateSwipe(rawTranslationX: gesture.translation(in: collectionView).x, in: collectionView)

        case .ended:
            let triggeredQuoteId = ReplySwipeQuotePolicy.isTriggered(dampedX: currentDampedX) ? activeQuoteId : nil
            settleBackWithSpring()
            if let quoteId = triggeredQuoteId {
                onTriggerQuote(quoteId)
            }

        case .cancelled, .failed:
            settleBackWithSpring()

        default:
            break
        }
    }

    private func updateSwipe(rawTranslationX: CGFloat, in collectionView: UICollectionView) {
        guard let quoteId = activeQuoteId else { return }
        let dampedX = ReplySwipeQuotePolicy.dampedTranslation(for: rawTranslationX)
        currentDampedX = dampedX

        let matchingCells = visibleCells(for: quoteId, in: collectionView)
        let matchingSet = Set(matchingCells.map(ObjectIdentifier.init))

        // 复位曾经平移过但不再属于当前联动组的 cell
        for previous in translatedCells.allObjects where !matchingSet.contains(ObjectIdentifier(previous)) {
            previous.transform = .identity
            translatedCells.remove(previous)
        }

        let transform = dampedX > 0 ? CGAffineTransform(translationX: dampedX, y: 0) : .identity
        var groupMinY = CGFloat.greatestFiniteMagnitude
        var groupMaxY = -CGFloat.greatestFiniteMagnitude

        for cell in matchingCells {
            cell.transform = transform
            translatedCells.add(cell)
            let cellMinY = cell.center.y - cell.bounds.height / 2
            let cellMaxY = cell.center.y + cell.bounds.height / 2
            if cellMinY < groupMinY { groupMinY = cellMinY }
            if cellMaxY > groupMaxY { groupMaxY = cellMaxY }
        }

        guard !matchingCells.isEmpty else {
            indicatorBadge.isHidden = true
            return
        }

        let progress = ReplySwipeQuotePolicy.progress(for: dampedX)
        let triggered = ReplySwipeQuotePolicy.isTriggered(dampedX: dampedX)
        if triggered != hasCrossedThreshold {
            hasCrossedThreshold = triggered
            if triggered {
                impactFeedback.impactOccurred()
            }
            indicatorBadge.setTriggered(triggered, animated: true)
        }

        let visibleMinY = collectionView.bounds.minY + collectionView.adjustedContentInset.top
        let visibleMaxY = collectionView.bounds.maxY - collectionView.adjustedContentInset.bottom
        let centerY = ReplySwipeQuotePolicy.indicatorCenterY(
            groupMinY: groupMinY,
            groupMaxY: groupMaxY,
            visibleMinY: visibleMinY,
            visibleMaxY: visibleMaxY
        )
        let centerX = collectionView.bounds.minX
            + Self.badgeRestingLeadingOffset
            - Self.badgeFollowOffset * (1 - progress)

        indicatorBadge.isHidden = progress <= Self.badgeVisibilityEpsilon
        indicatorBadge.alpha = progress
        indicatorBadge.center = CGPoint(x: centerX, y: centerY)
        let scale = Self.badgeMinScale + (1 - Self.badgeMinScale) * progress
        indicatorBadge.transform = CGAffineTransform(scaleX: scale, y: scale)
        collectionView.sendSubviewToBack(indicatorBadge)
    }

    private func settleBackWithSpring() {
        let cellsToReset = translatedCells.allObjects
        activeQuoteId = nil
        pendingQuoteId = nil
        hasCrossedThreshold = false
        currentDampedX = 0
        translatedCells.removeAllObjects()

        guard !cellsToReset.isEmpty || !indicatorBadge.isHidden else { return }

        if UIAccessibility.isReduceMotionEnabled {
            for cell in cellsToReset { cell.transform = .identity }
            hideIndicatorImmediately()
            return
        }

        let badge = indicatorBadge
        UIView.animate(
            withDuration: Self.settleDuration,
            delay: 0,
            usingSpringWithDamping: Self.settleDamping,
            initialSpringVelocity: 0,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            for cell in cellsToReset {
                cell.transform = .identity
            }
            badge.alpha = 0
            badge.transform = CGAffineTransform(scaleX: Self.badgeMinScale, y: Self.badgeMinScale)
        } completion: { [weak self] _ in
            guard let self, self.activeQuoteId == nil else { return }
            self.hideIndicatorImmediately()
        }
    }

    private func resetStateImmediately() {
        for cell in translatedCells.allObjects {
            cell.transform = .identity
        }
        translatedCells.removeAllObjects()
        activeQuoteId = nil
        pendingQuoteId = nil
        hasCrossedThreshold = false
        currentDampedX = 0
        hideIndicatorImmediately()
    }

    private func hideIndicatorImmediately() {
        indicatorBadge.isHidden = true
        indicatorBadge.alpha = 0
        indicatorBadge.transform = .identity
        indicatorBadge.setTriggered(false, animated: false)
    }

    private func visibleCells(for quoteId: String, in collectionView: UICollectionView) -> [UICollectionViewCell] {
        let pairs: [(cell: UICollectionViewCell, quoteId: String?)] = collectionView.indexPathsForVisibleItems.compactMap { indexPath in
            guard let cell = collectionView.cellForItem(at: indexPath) else { return nil }
            return (cell, resolveQuoteId(indexPath))
        }
        let matched = ReplySwipeQuotePolicy.matchingIndices(
            in: pairs.map(\.quoteId),
            targetQuoteId: quoteId
        )
        return matched.map { pairs[$0].cell }
    }

    /// 命中位置若位于嵌套横向可滚动容器（代码块/表格）且尚未滚回最左端，则优先让内部横滑
    private func shouldDeferToNestedHorizontalScroll(
        at location: CGPoint,
        in collectionView: UICollectionView
    ) -> Bool {
        var current = collectionView.hitTest(location, with: nil)
        while let view = current, view !== collectionView {
            if let scrollView = view as? UIScrollView,
               ReplySwipeQuotePolicy.shouldDeferToInnerHorizontalScroll(
                   contentWidth: scrollView.contentSize.width,
                   boundsWidth: scrollView.bounds.width,
                   contentOffsetX: scrollView.contentOffset.x,
                   adjustedLeftInset: scrollView.adjustedContentInset.left
               ) {
                return true
            }
            current = view.superview
        }
        return false
    }
}

/// 右滑引用时在回复左侧渐显的圆形图标徽章
@MainActor
private final class ReplySwipeQuoteBadgeView: UIView {
    /// 徽章直径（与「回到底部」圆形玻璃按钮同档位）
    private static let badgeSize: CGFloat = DS.Control.jumpToBottomSize
    /// 徽章内符号字号
    private static let symbolPointSize: CGFloat = DS.FontSize.lg
    /// 达标瞬间缩放动画时长（秒）
    private static let pulseDuration: TimeInterval = 0.22
    /// 达标瞬间放大比例
    private static let pulseScale: CGFloat = 1.15
    /// 徽章激活态颜色过渡时长（秒）
    private static let colorTransitionDuration: TimeInterval = 0.16

    private let iconView: UIImageView = {
        let config = UIImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .semibold)
        let image = UIImage(systemName: InlineToken.quoteSymbol, withConfiguration: config)
        let view = UIImageView(image: image)
        view.contentMode = .center
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    override init(frame: CGRect) {
        let size = Self.badgeSize
        super.init(frame: CGRect(x: 0, y: 0, width: size, height: size))
        layer.cornerRadius = size / 2
        layer.cornerCurve = .continuous
        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setTriggered(false, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func setTriggered(_ triggered: Bool, animated: Bool) {
        let bgColor: UIColor = triggered ? UIColor(BrandTheme.accent) : .tertiarySystemFill
        let tintColor: UIColor = triggered ? UIColor(BrandTheme.onAccent) : .secondaryLabel
        let applyColors = {
            self.backgroundColor = bgColor
            self.iconView.tintColor = tintColor
        }
        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            applyColors()
            return
        }
        UIView.animate(withDuration: Self.colorTransitionDuration) {
            applyColors()
        }
        if triggered {
            UIView.animate(withDuration: Self.pulseDuration / 2) {
                self.iconView.transform = CGAffineTransform(scaleX: Self.pulseScale, y: Self.pulseScale)
            } completion: { _ in
                UIView.animate(withDuration: Self.pulseDuration / 2) {
                    self.iconView.transform = .identity
                }
            }
        }
    }
}
