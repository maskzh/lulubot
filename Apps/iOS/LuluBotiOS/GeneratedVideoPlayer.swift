import LuluBotCore
import LuluBotDesign
import SwiftUI
import AVKit

/// 生成内容视频播放页：复用系统 AVPlayerViewController 直接播放 HTTP 内容地址（服务端支持 Range 拖动）
struct GeneratedVideoPlayerSheet: View {
    let id: String
    let url: URL
    let title: String
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            GeneratedVideoPlayerRepresentable(url: url)
                .ignoresSafeArea()
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                        }
                        .tint(.primary)
                        .accessibilityLabel(L("关闭", "Close"))
                    }
                }
        }
    }
}

/// AVPlayerViewController 的 SwiftUI 桥接：页面卸载时暂停播放
private struct GeneratedVideoPlayerRepresentable: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = AVPlayer(url: url)
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if let current = controller.player?.currentItem?.asset as? AVURLAsset, current.url != url {
            controller.player = AVPlayer(url: url)
        }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        controller.player?.pause()
    }
}
