import LuluBotClient
import LuluBotCore
import SwiftUI

/// 轻提示胶囊（Mac 与 iOS 共用样式）：iOS 浮在页面顶部，Mac 浮在顶栏下方
public struct ToastCapsule: View {
    private let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var body: some View {
        Text(message)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, DS.Spacing.xxl)
            .padding(.vertical, DS.Spacing.md)
            .glassEffect(.regular, in: .capsule)
    }
}

/// 远程文件下载中的顶部加载胶囊（Mac 与 iOS 共用）：与 `ToastCapsule` 同源玻璃样式，展示文件名、进度并支持取消
public struct RemoteDownloadToast: View {
    private let download: RemoteFiles.ActiveDownload
    private let onCancel: (() -> Void)?

    /// 环形进度条线宽
    private static let ringLineWidth: CGFloat = 2
    /// 环形进度底轨不透明度
    private static let trackOpacity: Double = 0.2
    /// 进度弧推进动画时长（秒）
    private static let progressAnimationDuration: Double = 0.2

    public init(_ download: RemoteFiles.ActiveDownload, onCancel: (() -> Void)? = nil) {
        self.download = download
        self.onCancel = onCancel
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.md) {
            progressIndicator
                .frame(width: DS.Avatar.xs, height: DS.Avatar.xs)

            Text(L("正在下载 \(download.displayName)", "Downloading \(download.displayName)"))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)

            if let progress = download.progress, progress > 0 {
                Text("\(Int((min(progress, 1) * 100).rounded()))%")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }

            if let onCancel {
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("取消下载", "Cancel download"))
            }
        }
        .frame(maxWidth: DS.Layout.capsuleMaxWidth)
        .padding(.horizontal, DS.Spacing.xl)
        .padding(.vertical, DS.Spacing.md)
        .glassEffect(.regular, in: .capsule)
    }

    @ViewBuilder
    private var progressIndicator: some View {
        if let progress = download.progress, progress > 0 {
            ZStack {
                Circle()
                    .stroke(.primary.opacity(Self.trackOpacity), lineWidth: Self.ringLineWidth)
                Circle()
                    .trim(from: 0, to: min(progress, 1))
                    .stroke(style: StrokeStyle(lineWidth: Self.ringLineWidth, lineCap: .round))
                    .foregroundStyle(.primary)
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: Self.progressAnimationDuration), value: progress)
            }
        } else {
            ProgressView()
                .controlSize(.small)
        }
    }
}
