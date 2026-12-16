#if canImport(UIKit)
import LuluBotClient
import LuluBotCore
import SwiftUI
import UIKit

/// iOS 纯 UIKit 横向文件卡片列表：每张卡片是独立 `UIView`，
/// 直接挂载 `UIContextMenuInteraction`，由 UIKit 原生处理单卡抬起高亮、原位隐藏、同行其他卡片留存与收起动画。
struct UIKitFileAttachmentListRepresentable: UIViewRepresentable {
    let entries: [FileAttachmentCardModel]
    let remoteFiles: RemoteFiles
    let edgeBleed: CGFloat
    let onPreview: (MediaReference) -> Void

    func makeUIView(context: Context) -> FileAttachmentScrollView {
        FileAttachmentScrollView(edgeBleed: edgeBleed)
    }

    func updateUIView(_ uiView: FileAttachmentScrollView, context: Context) {
        uiView.update(entries: entries, remoteFiles: remoteFiles, edgeBleed: edgeBleed, onPreview: onPreview)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: FileAttachmentScrollView, context: Context) -> CGSize? {
        let height = FileAttachmentCardUIView.preferredHeight(for: uiView.traitCollection)
        let width: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 0 {
            width = proposedWidth
        } else {
            let count = CGFloat(entries.count)
            let cardsWidth = count * DS.Layout.fileCardWidth + max(0, count - 1) * DS.Spacing.md
            width = cardsWidth + edgeBleed * 2
        }
        return CGSize(width: width, height: height)
    }
}

/// 横向滚动容器：内容区左右按 `edgeBleed` 缩进，滑动时贴屏幕边缘自然裁切
final class FileAttachmentScrollView: UIScrollView {
    private let stackView = UIStackView()
    private var cardViews: [FileAttachmentCardUIView] = []
    private var currentEdgeBleed: CGFloat

    init(edgeBleed: CGFloat) {
        self.currentEdgeBleed = edgeBleed
        super.init(frame: .zero)
        backgroundColor = .clear
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        delaysContentTouches = true
        contentInsetAdjustmentBehavior = .never
        contentInset = UIEdgeInsets(top: 0, left: edgeBleed, bottom: 0, right: edgeBleed)

        stackView.axis = .horizontal
        stackView.alignment = .fill
        stackView.distribution = .fill
        stackView.spacing = DS.Spacing.md
        stackView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor),
            stackView.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor),
            stackView.leadingAnchor.constraint(equalTo: contentLayoutGuide.leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor),
            stackView.heightAnchor.constraint(equalTo: frameLayoutGuide.heightAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(entries: [FileAttachmentCardModel], remoteFiles: RemoteFiles, edgeBleed: CGFloat, onPreview: @escaping (MediaReference) -> Void) {
        if currentEdgeBleed != edgeBleed {
            currentEdgeBleed = edgeBleed
            contentInset = UIEdgeInsets(top: 0, left: edgeBleed, bottom: 0, right: edgeBleed)
        }

        // 复用现有卡片视图，避免更新下载进度或已下载状态时重建视图导致滚动跳动
        while cardViews.count > entries.count {
            let removed = cardViews.removeLast()
            stackView.removeArrangedSubview(removed)
            removed.removeFromSuperview()
        }
        while cardViews.count < entries.count {
            let card = FileAttachmentCardUIView()
            stackView.addArrangedSubview(card)
            cardViews.append(card)
        }

        for (card, entry) in zip(cardViews, entries) {
            card.configure(with: entry, remoteFiles: remoteFiles) {
                onPreview(entry.item)
            }
        }
    }
}

/// 单张纯 UIKit 文件卡片：自带单击预览与原生 `UIContextMenuInteraction`
final class FileAttachmentCardUIView: UIView, UIContextMenuInteractionDelegate {
    private let iconContainer = UIView()
    private let iconImageView = UIImageView()
    private let progressRingView = DownloadRingUIView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let downloadedIconView = UIImageView()

    private var currentEntry: FileAttachmentCardModel?
    private var remoteFiles: RemoteFiles = .shared
    private var onPreview: (() -> Void)?

    /// 卡片细边框透明度（与 `DS.Stroke.subtleBorder` 一致）
    private static let subtleBorderAlpha: CGFloat = 0.10
    /// 文件类型 SF Symbol 点号
    private static let symbolPointSize: CGFloat = 22

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupAppearance()
        setupHierarchy()
        setupInteractions()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 计算与当前动态字体匹配的单卡高度（离屏行高测量与布局共用）
    static func preferredHeight(for traitCollection: UITraitCollection) -> CGFloat {
        let titleFont = Self.titleFont(for: traitCollection)
        let subtitleFont = Self.subtitleFont(for: traitCollection)
        let textHeight = ceil(titleFont.lineHeight) + DS.Spacing.xxs + ceil(subtitleFont.lineHeight)
        let contentHeight = max(DS.Layout.fileIconSize, textHeight)
        return ceil(contentHeight + DS.Spacing.md * 2)
    }

    private static func titleFont(for traitCollection: UITraitCollection) -> UIFont {
        let base = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: traitCollection)
        return UIFont.systemFont(ofSize: base.pointSize, weight: .medium)
    }

    private static func subtitleFont(for traitCollection: UITraitCollection) -> UIFont {
        UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
    }

    private func setupAppearance() {
        backgroundColor = .quaternarySystemFill
        layer.cornerRadius = DS.Radius.lg
        layer.cornerCurve = .continuous
        clipsToBounds = true
        updateBorderStyle()

        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self, UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.updateBorderStyle()
            self.updateFonts()
        }
    }

    private func updateBorderStyle() {
        let scale = max(traitCollection.displayScale, 1)
        layer.borderWidth = 1 / scale
        layer.borderColor = UIColor.label
            .resolvedColor(with: traitCollection)
            .withAlphaComponent(Self.subtleBorderAlpha)
            .cgColor
    }

    private func updateFonts() {
        titleLabel.font = Self.titleFont(for: traitCollection)
        subtitleLabel.font = Self.subtitleFont(for: traitCollection)
    }

    private func setupHierarchy() {
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: DS.Layout.fileCardWidth).isActive = true

        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconContainer.widthAnchor.constraint(equalToConstant: DS.Layout.fileIconSize),
            iconContainer.heightAnchor.constraint(equalToConstant: DS.Layout.fileIconSize)
        ])

        iconImageView.contentMode = .scaleAspectFit
        iconImageView.tintColor = .secondaryLabel
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.addSubview(iconImageView)

        progressRingView.translatesAutoresizingMaskIntoConstraints = false
        progressRingView.isHidden = true
        iconContainer.addSubview(progressRingView)

        NSLayoutConstraint.activate([
            iconImageView.topAnchor.constraint(equalTo: iconContainer.topAnchor),
            iconImageView.bottomAnchor.constraint(equalTo: iconContainer.bottomAnchor),
            iconImageView.leadingAnchor.constraint(equalTo: iconContainer.leadingAnchor),
            iconImageView.trailingAnchor.constraint(equalTo: iconContainer.trailingAnchor),
            progressRingView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            progressRingView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            progressRingView.widthAnchor.constraint(equalToConstant: DS.Layout.fileDownloadRingSize),
            progressRingView.heightAnchor.constraint(equalToConstant: DS.Layout.fileDownloadRingSize)
        ])

        titleLabel.textColor = .label
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 1
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        updateFonts()

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.alignment = .leading
        textStack.spacing = DS.Spacing.xxs
        textStack.translatesAutoresizingMaskIntoConstraints = false

        let paletteConfig = UIImage.SymbolConfiguration(paletteColors: [.white, .systemGreen])
            .applying(UIImage.SymbolConfiguration(textStyle: .subheadline))
        downloadedIconView.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: paletteConfig)
        downloadedIconView.contentMode = .center
        downloadedIconView.isHidden = true
        downloadedIconView.accessibilityLabel = L("已下载", "Downloaded")
        downloadedIconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            downloadedIconView.widthAnchor.constraint(equalToConstant: DS.Control.smallIconButtonSize),
            downloadedIconView.heightAnchor.constraint(equalToConstant: DS.Control.smallIconButtonSize)
        ])

        let leftStack = UIStackView(arrangedSubviews: [iconContainer, textStack])
        leftStack.axis = .horizontal
        leftStack.alignment = .center
        leftStack.spacing = DS.Spacing.lg
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let rootStack = UIStackView(arrangedSubviews: [leftStack, downloadedIconView])
        rootStack.axis = .horizontal
        rootStack.alignment = .center
        rootStack.spacing = DS.Spacing.xs
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: DS.Spacing.md),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DS.Spacing.md),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.lg),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.lg)
        ])
    }

    private func setupInteractions() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        addGestureRecognizer(tap)
        addInteraction(UIContextMenuInteraction(delegate: self))
    }

    @objc private func handleTap() {
        onPreview?()
    }

    func configure(with entry: FileAttachmentCardModel, remoteFiles: RemoteFiles, onPreview: @escaping () -> Void) {
        self.remoteFiles = remoteFiles
        self.onPreview = onPreview
        guard currentEntry != entry else { return }
        currentEntry = entry

        titleLabel.text = entry.title
        subtitleLabel.text = entry.subtitle
        downloadedIconView.isHidden = !entry.showsDownloadedIcon

        if let progress = entry.downloadProgress {
            iconImageView.isHidden = true
            progressRingView.isHidden = false
            progressRingView.progress = progress
        } else {
            progressRingView.isHidden = true
            iconImageView.isHidden = false
            let config = UIImage.SymbolConfiguration(pointSize: Self.symbolPointSize, weight: .light)
            iconImageView.image = UIImage(systemName: entry.symbolName, withConfiguration: config)
        }
    }

    // MARK: - UIContextMenuInteractionDelegate

    func contextMenuInteraction(
        _: UIContextMenuInteraction,
        configurationForMenuAtLocation _: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let entry = currentEntry else { return nil }
        let previewAction = onPreview
        let model = entry.menuModel(remoteFiles: remoteFiles) {
            previewAction?()
        }
        guard !model.isEmpty else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            NativeMenuBuilder.uiMenu(model)
        }
    }

    func contextMenuInteraction(
        _: UIContextMenuInteraction,
        previewForHighlightingMenuWithConfiguration _: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        targetedPreview()
    }

    func contextMenuInteraction(
        _: UIContextMenuInteraction,
        previewForDismissingMenuWithConfiguration _: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        targetedPreview()
    }

    private func targetedPreview() -> UITargetedPreview? {
        guard window != nil, !bounds.isEmpty else { return nil }
        let parameters = UIPreviewParameters()
        // 卡片自身是半透明四级填充，抬起预览时垫实色页面底色，既不透出底层文字又与落回时零色差
        parameters.backgroundColor = .systemBackground
        parameters.visiblePath = UIBezierPath(roundedRect: bounds, cornerRadius: DS.Radius.lg)
        return UITargetedPreview(view: self, parameters: parameters)
    }
}

/// 纯 UIKit 下载进度圆环（与 `DownloadProgressRing` 外观一致）
private final class DownloadRingUIView: UIView {
    private let trackLayer = CAShapeLayer()
    private let progressLayer = CAShapeLayer()

    /// 进度环描边宽度
    private static let lineWidth: CGFloat = 2
    /// 轨道底环透明度
    private static let trackAlpha: CGFloat = 0.2

    var progress: Double = 0 {
        didSet {
            progressLayer.strokeEnd = CGFloat(min(max(progress, 0), 1))
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        trackLayer.fillColor = UIColor.clear.cgColor
        trackLayer.lineWidth = Self.lineWidth
        layer.addSublayer(trackLayer)

        progressLayer.fillColor = UIColor.clear.cgColor
        progressLayer.lineWidth = Self.lineWidth
        progressLayer.lineCap = .round
        progressLayer.strokeEnd = 0
        layer.addSublayer(progressLayer)

        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.updateColors()
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = max(0, min(bounds.width, bounds.height) / 2 - Self.lineWidth / 2)
        let path = UIBezierPath(
            arcCenter: center,
            radius: radius,
            startAngle: -.pi / 2,
            endAngle: .pi * 1.5,
            clockwise: true
        ).cgPath
        trackLayer.path = path
        progressLayer.path = path
    }

    private func updateColors() {
        let base = UIColor.secondaryLabel.resolvedColor(with: traitCollection)
        trackLayer.strokeColor = base.withAlphaComponent(Self.trackAlpha).cgColor
        progressLayer.strokeColor = base.cgColor
    }
}
#endif
