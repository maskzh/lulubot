import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// 图片预览条目（远程文件由页面按需下载并解码）
struct ImagePreviewItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let title: String
    /// 制品远程图片所属服务器稳定 ID，用于缓存分区；本机文件预览为 nil
    let serverId: String?

    init(id: String? = nil, url: URL, title: String, serverId: String? = nil) {
        self.id = id ?? url.absoluteString
        self.url = url
        self.title = title
        self.serverId = serverId
    }
}

/// 图片预览当前是否处于放大态（放大时暂停外层下滑关闭手势与横向翻页，把拖动留给图片平移）
@MainActor
@Observable
final class ImagePreviewZoomTracker {
    var isZoomed = false
}

/// iOS 端图片 `.pageSheet` 预览页：标题栏关闭/分享与 Markdown 预览保持一致，支持多图左右翻页、双指缩放与下滑关闭
struct ImageFilePreviewSheet: View {
    let items: [ImagePreviewItem]
    let remoteFiles: RemoteFiles
    let zoomTracker: ImagePreviewZoomTracker
    let onClose: () -> Void

    @State private var currentIndex: Int
    @State private var loadedImages: [String: UIImage] = [:]
    @State private var localURLs: [String: URL] = [:]
    @State private var failedIDs: Set<String> = []
    @State private var loadingIDs: Set<String> = []

    init(
        items: [ImagePreviewItem],
        initialIndex: Int,
        remoteFiles: RemoteFiles,
        zoomTracker: ImagePreviewZoomTracker,
        onClose: @escaping () -> Void
    ) {
        self.items = items
        self.remoteFiles = remoteFiles
        self.zoomTracker = zoomTracker
        self.onClose = onClose
        _currentIndex = State(initialValue: min(max(initialIndex, 0), max(items.count - 1, 0)))
    }

    private var currentItem: ImagePreviewItem? {
        items.indices.contains(currentIndex) ? items[currentIndex] : items.first
    }

    private var navigationTitle: String {
        guard let currentItem else { return L("图片", "Image") }
        let trimmed = currentItem.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty
            ? (currentItem.url.lastPathComponent.isEmpty ? L("图片", "Image") : currentItem.url.lastPathComponent)
            : trimmed
        return items.count > 1 ? "\(name) (\(currentIndex + 1)/\(items.count))" : name
    }

    var body: some View {
        NavigationStack {
            Group {
                if items.count == 1, let item = items.first {
                    page(for: item, index: 0)
                } else {
                    TabView(selection: $currentIndex) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            page(for: item, index: index)
                                .tag(index)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .always))
                    .indexViewStyle(.page(backgroundDisplayMode: .always))
                    .scrollDisabled(zoomTracker.isZoomed)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DS.Surface.pageBackground)
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel(L("关闭", "Close"))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if let currentItem, let localURL = localURLs[currentItem.id] {
                        ShareLink(item: localURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel(L("分享", "Share"))
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .task(id: currentIndex) {
            zoomTracker.isZoomed = false
            loadNeighbors()
        }
        .onChange(of: currentIndex) { _, _ in
            zoomTracker.isZoomed = false
            loadNeighbors()
        }
    }

    @ViewBuilder
    private func page(for item: ImagePreviewItem, index: Int) -> some View {
        let isActive = index == currentIndex
        ZStack {
            if let image = loadedImages[item.id] {
                ZoomableImagePage(image: image, isActive: isActive) { zoomed in
                    if isActive {
                        zoomTracker.isZoomed = zoomed
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if failedIDs.contains(item.id) {
                VStack(spacing: DS.Spacing.md) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(.tertiary)
                    Text(L("无法加载图片", "Unable to load image"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView()
            }
        }
        .padding(.bottom, items.count > 1 ? DS.Spacing.xxxl : 0)
    }

    private func loadNeighbors() {
        for index in [currentIndex - 1, currentIndex, currentIndex + 1] {
            loadImage(at: index)
        }
    }

    private func loadImage(at index: Int) {
        guard items.indices.contains(index) else { return }
        let item = items[index]
        guard loadedImages[item.id] == nil, !failedIDs.contains(item.id), !loadingIDs.contains(item.id) else { return }
        loadingIDs.insert(item.id)
        Task { @MainActor in
            let result = await RemoteMedia.loadFullImage(url: item.url, remoteFiles: remoteFiles, serverId: item.serverId)
            loadingIDs.remove(item.id)
            if let result {
                loadedImages[item.id] = result.image
                localURLs[item.id] = result.localURL
            } else {
                failedIDs.insert(item.id)
            }
        }
    }
}

/// 图片预览 pageSheet 宿主：接管垂直下滑手势关闭（避免被横向分页滚动视图或系统 Sheet 行为吞掉）
private enum ImagePreviewDismissMetrics {
    /// 下滑位移触发关闭的阈值（pt）
    static let translation: CGFloat = 100
    /// 快速下滑速度触发关闭的阈值（pt/s）
    static let velocity: CGFloat = 800
}

final class ImagePreviewHostingController<Content: View>: UIHostingController<Content>, UIGestureRecognizerDelegate {
    private let zoomTracker: ImagePreviewZoomTracker

    init(rootView: Content, zoomTracker: ImagePreviewZoomTracker) {
        self.zoomTracker = zoomTracker
        super.init(rootView: rootView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSwipeDown(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        view.addGestureRecognizer(pan)
    }

    /// 只接管竖直向下的拖动，水平滑动继续交给图片分页；图片放大时交给内部滚动视图平移
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard !zoomTracker.isZoomed, let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        let velocity = pan.velocity(in: view)
        return velocity.y > 0 && abs(velocity.y) > abs(velocity.x)
    }

    /// 允许与分页 ScrollView 的横向手势并行识别
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    @objc private func handleSwipeDown(_ pan: UIPanGestureRecognizer) {
        // 系统 Sheet 自身已开始交互式关闭时不再重复 dismiss；图片放大时不响应下滑关闭
        guard pan.state == .ended, !zoomTracker.isZoomed, !isBeingDismissed, transitionCoordinator == nil else { return }
        let translation = pan.translation(in: view)
        let velocity = pan.velocity(in: view)
        guard translation.y > 0, abs(translation.y) > abs(translation.x) else { return }
        if translation.y > ImagePreviewDismissMetrics.translation || (translation.y > 24 && velocity.y > ImagePreviewDismissMetrics.velocity) {
            dismiss(animated: true)
        }
    }
}

/// 单页可双指缩放的图片视图：UIKit UIScrollView 负责捏合与放大后的平移，未放大时禁掉内部 pan 让横向分页接管
private struct ZoomableImagePage: UIViewRepresentable {
    let image: UIImage
    let isActive: Bool
    let onZoomChange: (Bool) -> Void

    func makeUIView(context: Context) -> ZoomableImageScrollView {
        let scrollView = ZoomableImageScrollView()
        scrollView.onZoomChange = onZoomChange
        scrollView.setImage(image)
        scrollView.setActive(isActive)
        return scrollView
    }

    func updateUIView(_ scrollView: ZoomableImageScrollView, context: Context) {
        scrollView.onZoomChange = onZoomChange
        scrollView.setImage(image)
        scrollView.setActive(isActive)
    }
}

/// 支持双指捏合放大缩小的单图滚动视图（最大 4x）；未放大时禁用 pan，放大后启用平移
final class ZoomableImageScrollView: UIScrollView, UIScrollViewDelegate {
    /// 最大放大倍率
    private static let maximumZoomScale: CGFloat = 4
    /// 判定是否处于放大态的容差
    private static let zoomedTolerance: CGFloat = 1.001

    var onZoomChange: ((Bool) -> Void)?

    private let imageView = UIImageView()
    private var lastZoomed = false
    private var lastLaidOutSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = Self.maximumZoomScale
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .clear
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = false
        addSubview(imageView)
        // 未放大时内部不接管拖动，横向滑动直接交给外层分页
        panGestureRecognizer.isEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setImage(_ image: UIImage) {
        if imageView.image !== image {
            imageView.image = image
            if !isZoomed {
                imageView.frame = bounds
                contentSize = bounds.size
            }
        }
        setNeedsLayout()
    }

    /// 切到其他页时把上一页的缩放复位并关闭内部 pan
    func setActive(_ active: Bool) {
        guard !active else { return }
        if isZoomed {
            setZoomScale(1, animated: false)
        }
        panGestureRecognizer.isEnabled = false
        lastZoomed = false
    }

    private var isZoomed: Bool {
        zoomScale > Self.zoomedTolerance
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != lastLaidOutSize else { return }
        lastLaidOutSize = bounds.size
        if !isZoomed {
            imageView.frame = bounds
            contentSize = bounds.size
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let zoomed = isZoomed
        panGestureRecognizer.isEnabled = zoomed
        if zoomed != lastZoomed {
            lastZoomed = zoomed
            onZoomChange?(zoomed)
        }
    }
}
