import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import AVKit

/// 制品视频播放页：复用系统 AVPlayerViewController 直接播放 HTTP 内容地址（服务端支持 Range 拖动），并支持缓存后分享/保存
struct ArtifactVideoPlayerSheet: View {
    let url: URL
    let serverId: String
    let title: String
    let onClose: () -> Void

    @State private var isPreparingShare = false

    var body: some View {
        NavigationStack {
            ArtifactVideoPlayerRepresentable(url: url)
                .ignoresSafeArea()
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(role: .close, action: onClose)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            shareVideo()
                        } label: {
                            if isPreparingShare {
                                ProgressView()
                            } else {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                        .disabled(isPreparingShare)
                        .accessibilityLabel(L("分享", "Share"))
                    }
                }
        }
    }

    private func shareVideo() {
        guard !isPreparingShare else { return }
        isPreparingShare = true
        Task { @MainActor in
            defer { isPreparingShare = false }
            guard let localURL = await ArtifactMediaCache.localURL(for: url, serverId: serverId) else { return }
            RemoteMedia.presentShareSheet(localURL: localURL)
        }
    }
}

/// AVPlayerViewController 的 SwiftUI 桥接：页面卸载时暂停播放
private struct ArtifactVideoPlayerRepresentable: UIViewControllerRepresentable {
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
