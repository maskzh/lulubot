import LuluBotClient
import LuluBotCore
import LuluBotDesign
import UIKit

/// iOS 进程内原生图片查看器：
/// - 静态光栅图完全在进程内经 ImageIO 后台异步解码渲染，彻底消除 `QLPreviewController` 首次 XPC 冷启动（400ms–1.2s）
/// - 采用 `.overFullScreen` + 自驱动淡入/下拉淡出动画，绝不卸载底层 `ChatViewController`，
///   关闭时不触发 `viewWillAppear` / `viewDidLayoutSubviews` / Liquid Glass 重采样与键盘回弹闪烁
@MainActor
final class InProcessImagePreviewController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    /// 入场动画时长（秒）
    private static let presentDuration: TimeInterval = 0.18
    /// 退场动画时长（秒）
    private static let dismissDuration: TimeInterval = 0.16
    /// 拖拽取消后的回弹动画时长（秒）
    private static let bounceBackDuration: TimeInterval = 0.24
    /// 工具栏显隐切换时长（秒）
    private static let chromeToggleDuration: TimeInterval = 0.18
    /// 入场初始缩放比例
    private static let initialScale: CGFloat = 0.94
    /// 触发下拉关闭的最小竖直位移（pt）
    private static let dismissDragDistance: CGFloat = 100
    /// 触发下拉关闭的最小竖直速度（pt/s）
    private static let dismissDragVelocity: CGFloat = 650
    /// 拖拽关闭时背景淡出与缩放衰减的参考距离（pt）
    private static let dragProgressDivisor: CGFloat = 320
    /// 拖拽过程中图片的最小缩放系数
    private static let minDragScale: CGFloat = 0.72
    /// 顶部操作按钮直径（pt）
    private static let toolbarButtonSize: CGFloat = 40
    /// 顶部操作按钮图标点号（pt）
    private static let toolbarSymbolPointSize: CGFloat = 16
    /// 顶部工具栏高度（pt）
    private static let toolbarHeight: CGFloat = 52
    /// 顶部按钮背景不透明度
    private static let buttonBackdropOpacity: CGFloat = 0.42
    /// 拖拽取消回弹动画的弹簧阻尼系数
    private static let bounceSpringDamping: CGFloat = 0.85
    /// 拖拽取消回弹动画的初始弹簧速度
    private static let bounceInitialVelocity: CGFloat = 0.4
    /// 放大判定的浮点容差
    private static let zoomEpsilon: CGFloat = 0.01

    private let sourceURL: URL
    private let isRemote: Bool
    private let displayName: String
    private let maxPixelSize: Int
    private let initialImage: UIImage?
    private let isInitiallyFullResolution: Bool
    private let onError: ((String) -> Void)?
    private let onDismissed: (() -> Void)?

    private var resolvedLocalURL: URL?
    private var loadTask: Task<Void, Never>?
    private var isChromeVisible = true
    private var isDismissing = false
    private var hasNotifiedDismissed = false
    private var hasAnimatedIn = false

    private let backdropView = UIView()
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let topBar = UIView()
    private let titleLabel = UILabel()
    private let closeButton = UIButton(type: .system)
    private let shareButton = UIButton(type: .system)

    init(
        sourceURL: URL,
        localURL: URL?,
        isRemote: Bool,
        displayName: String,
        maxPixelSize: Int,
        initialImage: UIImage?,
        isFullResolution: Bool,
        onError: ((String) -> Void)? = nil,
        onDismissed: (() -> Void)? = nil
    ) {
        self.sourceURL = sourceURL
        self.resolvedLocalURL = localURL
        self.isRemote = isRemote
        self.displayName = displayName
        self.maxPixelSize = maxPixelSize
        self.initialImage = initialImage
        self.isInitiallyFullResolution = isFullResolution
        self.onError = onError
        self.onDismissed = onDismissed
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalPresentationCapturesStatusBarAppearance = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        setupBackdrop()
        setupScrollView()
        setupSpinner()
        setupTopBar()
        setupGestures()

        if let initialImage {
            imageView.image = initialImage
            shareButton.isEnabled = resolvedLocalURL != nil
            if !isInitiallyFullResolution {
                spinner.startAnimating()
            }
        } else {
            shareButton.isEnabled = false
            spinner.startAnimating()
        }

        // 准备无闪烁淡入初始态
        backdropView.alpha = 0
        topBar.alpha = 0
        scrollView.alpha = 0
        scrollView.transform = CGAffineTransform(scaleX: Self.initialScale, y: Self.initialScale)

        if !isInitiallyFullResolution {
            startLoadingFullImage()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasAnimatedIn else { return }
        hasAnimatedIn = true
        UIView.animate(
            withDuration: Self.presentDuration,
            delay: 0,
            options: [.curveEaseOut, .allowUserInteraction]
        ) {
            self.backdropView.alpha = 1
            self.topBar.alpha = 1
            self.scrollView.alpha = 1
            self.scrollView.transform = .identity
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            loadTask?.cancel()
            loadTask = nil
            notifyDismissedIfNeeded()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if scrollView.zoomScale <= ImagePreviewGeometry.minZoomScale + Self.zoomEpsilon {
            layoutImageViewForFit()
        } else {
            centerScrollContent()
        }
    }

    // MARK: - 视图搭建

    private func setupBackdrop() {
        backdropView.backgroundColor = .black
        backdropView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(backdropView)
        NSLayoutConstraint.activate([
            backdropView.topAnchor.constraint(equalTo: view.topAnchor),
            backdropView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backdropView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func setupScrollView() {
        scrollView.delegate = self
        scrollView.minimumZoomScale = ImagePreviewGeometry.minZoomScale
        scrollView.maximumZoomScale = ImagePreviewGeometry.maxZoomScale
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .clear
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        scrollView.addSubview(imageView)
    }

    private func setupSpinner() {
        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    private func setupTopBar() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(topBar)

        configureCircleButton(closeButton, symbolName: "xmark", accessibilityLabel: L("关闭", "Close"))
        closeButton.addTarget(self, action: #selector(handleCloseTap), for: .touchUpInside)

        configureCircleButton(shareButton, symbolName: "square.and.arrow.up", accessibilityLabel: L("共享", "Share"))
        shareButton.addTarget(self, action: #selector(handleShareTap), for: .touchUpInside)

        titleLabel.text = displayName
        titleLabel.textColor = .white
        titleLabel.font = .preferredFont(forTextStyle: .subheadline)
        titleLabel.textAlignment = .center
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        topBar.addSubview(closeButton)
        topBar.addSubview(titleLabel)
        topBar.addSubview(shareButton)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: Self.toolbarHeight),

            closeButton.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: DS.Spacing.xxl),
            closeButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: Self.toolbarButtonSize),
            closeButton.heightAnchor.constraint(equalToConstant: Self.toolbarButtonSize),

            shareButton.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -DS.Spacing.xxl),
            shareButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            shareButton.widthAnchor.constraint(equalToConstant: Self.toolbarButtonSize),
            shareButton.heightAnchor.constraint(equalToConstant: Self.toolbarButtonSize),

            titleLabel.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: DS.Spacing.md),
            titleLabel.trailingAnchor.constraint(equalTo: shareButton.leadingAnchor, constant: -DS.Spacing.md),
            titleLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
        ])
    }

    private func configureCircleButton(_ button: UIButton, symbolName: String, accessibilityLabel: String) {
        let config = UIImage.SymbolConfiguration(pointSize: Self.toolbarSymbolPointSize, weight: .semibold)
        button.setImage(UIImage(systemName: symbolName, withConfiguration: config), for: .normal)
        button.tintColor = .white
        button.backgroundColor = UIColor.black.withAlphaComponent(Self.buttonBackdropOpacity)
        button.layer.cornerRadius = Self.toolbarButtonSize / 2
        button.clipsToBounds = true
        button.accessibilityLabel = accessibilityLabel
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func setupGestures() {
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleVerticalPan(_:)))
        pan.delegate = self
        view.addGestureRecognizer(pan)
    }

    // MARK: - 异步拉取与 ImageIO 解码

    private func startLoadingFullImage() {
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let localFile: URL?
            if let existing = self.resolvedLocalURL, FileManager.default.fileExists(atPath: existing.path) {
                localFile = existing
            } else if self.isRemote {
                localFile = await RemoteFiles.shared.fetch(self.sourceURL)
            } else {
                localFile = nil
            }
            guard !Task.isCancelled else { return }

            guard let localFile, FileManager.default.fileExists(atPath: localFile.path) else {
                self.spinner.stopAnimating()
                if self.imageView.image == nil {
                    let message = RemoteMedia.missingFileMessage(displayName: self.displayName, isRemote: self.isRemote)
                    self.dismissSmoothly {
                        self.onError?(message)
                    }
                }
                return
            }

            self.resolvedLocalURL = localFile
            self.shareButton.isEnabled = true

            guard let cgImage = await PreviewImageCache.shared.loadImage(
                for: localFile,
                maxPixelSize: self.maxPixelSize,
                priority: .userInitiated
            ) else {
                guard !Task.isCancelled else { return }
                self.spinner.stopAnimating()
                if self.imageView.image == nil {
                    let message = L("无法解码「\(self.displayName)」", "Unable to decode \"\(self.displayName)\"")
                    self.dismissSmoothly {
                        self.onError?(message)
                    }
                }
                return
            }
            guard !Task.isCancelled else { return }

            let decoded = UIImage(cgImage: cgImage)
            self.spinner.stopAnimating()
            let hadImage = self.imageView.image != nil
            self.imageView.image = decoded
            if self.scrollView.zoomScale <= ImagePreviewGeometry.minZoomScale + Self.zoomEpsilon {
                self.layoutImageViewForFit()
            }
            if !hadImage {
                self.imageView.alpha = 0
                UIView.animate(withDuration: Self.presentDuration) {
                    self.imageView.alpha = 1
                }
            }
        }
    }

    // MARK: - 排版与缩放居中

    private func layoutImageViewForFit() {
        let boundsSize = scrollView.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0 else {
            imageView.frame = CGRect(origin: .zero, size: boundsSize)
            scrollView.contentSize = boundsSize
            return
        }
        let widthRatio = boundsSize.width / image.size.width
        let heightRatio = boundsSize.height / image.size.height
        let fitRatio = min(widthRatio, heightRatio)
        let fittedSize = CGSize(
            width: floor(image.size.width * fitRatio),
            height: floor(image.size.height * fitRatio)
        )
        imageView.frame = CGRect(origin: .zero, size: fittedSize)
        scrollView.contentSize = fittedSize
        centerScrollContent()
    }

    private func centerScrollContent() {
        let boundsSize = scrollView.bounds.size
        let contentSize = scrollView.contentSize
        let offsetX = max(0, (boundsSize.width - contentSize.width) / 2)
        let offsetY = max(0, (boundsSize.height - contentSize.height) / 2)
        scrollView.contentInset = UIEdgeInsets(top: offsetY, left: offsetX, bottom: offsetY, right: offsetX)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerScrollContent()
    }

    // MARK: - 手势与按钮动作

    @objc private func handleSingleTap() {
        isChromeVisible.toggle()
        UIView.animate(withDuration: Self.chromeToggleDuration) {
            self.topBar.alpha = self.isChromeVisible ? 1 : 0
        }
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > ImagePreviewGeometry.minZoomScale + Self.zoomEpsilon {
            scrollView.setZoomScale(ImagePreviewGeometry.minZoomScale, animated: true)
            return
        }
        let targetScale = ImagePreviewGeometry.doubleTapZoomScale
        let tapPoint = gesture.location(in: imageView)
        let width = scrollView.bounds.width / targetScale
        let height = scrollView.bounds.height / targetScale
        let rect = CGRect(x: tapPoint.x - width / 2, y: tapPoint.y - height / 2, width: width, height: height)
        scrollView.zoom(to: rect, animated: true)
    }

    @objc private func handleVerticalPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view)
        let velocity = gesture.velocity(in: view)

        switch gesture.state {
        case .changed:
            let progress = min(1, abs(translation.y) / Self.dragProgressDivisor)
            let scale = max(Self.minDragScale, 1 - progress * (1 - Self.minDragScale))
            scrollView.transform = CGAffineTransform(translationX: translation.x, y: translation.y)
                .scaledBy(x: scale, y: scale)
            backdropView.alpha = max(0, 1 - progress)
            topBar.alpha = isChromeVisible ? max(0, 1 - progress * 2) : 0

        case .ended, .cancelled:
            let shouldDismiss = abs(translation.y) > Self.dismissDragDistance
                || abs(velocity.y) > Self.dismissDragVelocity
            if shouldDismiss {
                dismissSmoothly()
            } else {
                UIView.animate(
                    withDuration: Self.bounceBackDuration,
                    delay: 0,
                    usingSpringWithDamping: Self.bounceSpringDamping,
                    initialSpringVelocity: Self.bounceInitialVelocity,
                    options: [.allowUserInteraction]
                ) {
                    self.scrollView.transform = .identity
                    self.backdropView.alpha = 1
                    self.topBar.alpha = self.isChromeVisible ? 1 : 0
                }
            }

        default:
            break
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        guard scrollView.zoomScale <= ImagePreviewGeometry.minZoomScale + Self.zoomEpsilon else { return false }
        let velocity = pan.velocity(in: view)
        return abs(velocity.y) > abs(velocity.x)
    }

    @objc private func handleCloseTap() {
        dismissSmoothly()
    }

    @objc private func handleShareTap() {
        guard let url = resolvedLocalURL else { return }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = shareButton
        sheet.popoverPresentationController?.sourceRect = shareButton.bounds
        present(sheet, animated: true)
    }

    private func dismissSmoothly(completion: (() -> Void)? = nil) {
        guard !isDismissing else { return }
        isDismissing = true
        loadTask?.cancel()
        loadTask = nil

        UIView.animate(
            withDuration: Self.dismissDuration,
            delay: 0,
            options: [.curveEaseIn]
        ) {
            self.backdropView.alpha = 0
            self.topBar.alpha = 0
            self.scrollView.alpha = 0
            if self.scrollView.transform.isIdentity {
                self.scrollView.transform = CGAffineTransform(scaleX: Self.initialScale, y: Self.initialScale)
            }
        } completion: { _ in
            self.dismiss(animated: false) {
                self.notifyDismissedIfNeeded()
                completion?()
            }
        }
    }

    private func notifyDismissedIfNeeded() {
        guard !hasNotifiedDismissed else { return }
        hasNotifiedDismissed = true
        onDismissed?()
    }

    isolated deinit {
        loadTask?.cancel()
    }
}
