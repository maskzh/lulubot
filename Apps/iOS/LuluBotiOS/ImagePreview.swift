import LuluBotCore
import SwiftUI
import UIKit

/// 要全屏预览的图片：本机缓存文件与已解码的图片
struct ImagePreviewItem: Identifiable {
    let url: URL
    let image: UIImage
    var id: URL { url }
}

/// 图片全屏预览（同「信息」App）：从缩略图放大进入、下拉即可关闭；关闭与分享按钮常显，不用先点一下屏幕；双指或双击缩放
struct ImagePreview: View {
    let item: ImagePreviewItem

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZoomableImage(image: item.image) { dismiss() }
                .ignoresSafeArea()
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(L("关闭", "Close"), systemImage: "xmark", role: .close) { dismiss() }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        ShareLink(item: item.url)
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
        }
        // 只让预览本身用深色（不影响 App 其他界面）
        .environment(\.colorScheme, .dark)
    }
}

/// 可缩放的图片：UIScrollView 提供双指缩放与回弹，双击在原始大小与放大之间切换，缩放后图片始终居中；
/// 未放大时下拉图片跟手移动、背景渐隐，拉过一段或快速下滑即关闭
private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    let onDismiss: () -> Void

    /// 最大缩放倍数
    private static let maxZoom: CGFloat = 4
    /// 双击放大到的倍数
    private static let doubleTapZoom: CGFloat = 2.5
    /// 下拉超过该距离松手即关闭（pt）
    private static let dismissDistance: CGFloat = 120
    /// 下滑速度超过该值松手即关闭（pt/s）
    private static let dismissVelocity: CGFloat = 800
    /// 下拉多远时背景完全透明（pt）
    private static let fadeDistance: CGFloat = 400
    /// 没拉够松手时回弹的时长（秒）
    private static let bounceBackDuration: TimeInterval = 0.25

    func makeUIView(context: Context) -> CenteringScrollView {
        let scrollView = CenteringScrollView()
        scrollView.delegate = context.coordinator
        scrollView.maximumZoomScale = Self.maxZoom
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .black
        scrollView.imageView.image = image
        scrollView.imageView.contentMode = .scaleAspectFit
        scrollView.addSubview(scrollView.imageView)
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        let pullDown = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pulled(_:)))
        pullDown.delegate = context.coordinator
        scrollView.addGestureRecognizer(pullDown)
        return scrollView
    }

    func updateUIView(_ scrollView: CenteringScrollView, context: Context) {
        scrollView.imageView.image = image
    }

    func makeCoordinator() -> Coordinator { Coordinator(onDismiss: onDismiss) }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        let onDismiss: () -> Void

        init(onDismiss: @escaping () -> Void) {
            self.onDismiss = onDismiss
        }

        /// 只在未放大、且主要向下拉时接管（放大后的拖动留给滚动查看）
        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer, let scrollView = pan.view as? UIScrollView else { return true }
            let velocity = pan.velocity(in: scrollView)
            return scrollView.zoomScale <= scrollView.minimumZoomScale && velocity.y > abs(velocity.x)
        }

        @objc func pulled(_ pan: UIPanGestureRecognizer) {
            guard let scrollView = pan.view as? CenteringScrollView else { return }
            let offset = max(0, pan.translation(in: scrollView).y)
            switch pan.state {
            case .changed:
                scrollView.imageView.transform = CGAffineTransform(translationX: 0, y: offset)
                scrollView.backgroundColor = UIColor.black.withAlphaComponent(1 - min(1, offset / ZoomableImage.fadeDistance))
            case .ended, .cancelled:
                if offset > ZoomableImage.dismissDistance || pan.velocity(in: scrollView).y > ZoomableImage.dismissVelocity {
                    onDismiss()
                } else {
                    UIView.animate(withDuration: ZoomableImage.bounceBackDuration) {
                        scrollView.imageView.transform = .identity
                        scrollView.backgroundColor = .black
                    }
                }
            default:
                break
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? CenteringScrollView)?.imageView
        }

        @objc func doubleTapped(_ gesture: UITapGestureRecognizer) {
            guard let scrollView = gesture.view as? UIScrollView else { return }
            if scrollView.zoomScale > scrollView.minimumZoomScale {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            } else {
                // 以双击处为中心放大
                let point = gesture.location(in: (scrollView as? CenteringScrollView)?.imageView)
                let size = CGSize(width: scrollView.bounds.width / ZoomableImage.doubleTapZoom, height: scrollView.bounds.height / ZoomableImage.doubleTapZoom)
                scrollView.zoom(to: CGRect(origin: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2), size: size), animated: true)
            }
        }
    }

    /// 图片按宽高比铺进可视区，缩放后小于可视区的一边保持居中
    final class CenteringScrollView: UIScrollView {
        let imageView = UIImageView()

        override func layoutSubviews() {
            super.layoutSubviews()
            if zoomScale == minimumZoomScale, imageView.bounds.size != bounds.size {
                imageView.frame = CGRect(origin: .zero, size: bounds.size)
                contentSize = bounds.size
            }
            let frame = imageView.frame
            imageView.frame.origin = CGPoint(
                x: max(0, (bounds.width - frame.width) / 2),
                y: max(0, (bounds.height - frame.height) / 2)
            )
        }
    }
}
