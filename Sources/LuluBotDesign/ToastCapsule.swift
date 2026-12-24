import LuluBotClient
import LuluBotCore
import SwiftUI

/// 轻提示胶囊（Mac 与 iOS 共用样式）：iOS 浮在页面顶部，Mac 浮在顶栏下方；
/// 支持在左右挂载进度指示、取消按钮等附加内容（下载进度胶囊复用同一外壳）
public struct ToastCapsule: View {
    private let message: String
    private let leading: AnyView?
    private let trailing: AnyView?
    private let showsAccessories: Bool

    public init(_ message: String) {
        self.message = message
        self.leading = nil
        self.trailing = nil
        self.showsAccessories = false
    }

    public init<Leading: View, Trailing: View>(
        _ message: String,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.message = message
        self.leading = AnyView(leading())
        self.trailing = AnyView(trailing())
        self.showsAccessories = true
    }

    public var body: some View {
        Group {
            if showsAccessories {
                HStack(spacing: DS.Spacing.md) {
                    if let leading {
                        leading
                    }
                    title
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let trailing {
                        trailing
                    }
                }
                .padding(.horizontal, DS.Spacing.xl)
                .padding(.vertical, DS.Spacing.md)
            } else {
                title
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, DS.Spacing.xxl)
                    .padding(.vertical, DS.Spacing.md)
            }
        }
        .floatingNoticeGlass(in: Capsule())
    }

    private var title: some View {
        Text(message)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
    }
}

/// 漂浮轻提示、应用内通知与录音浮层统一的可读增强版 Liquid Glass 表面：
/// 下方垫柔化内衬压低底层锐利文字穿透，上层保留 Liquid Glass 边缘折射与立体高光，再叠细描边与克制阴影
extension View {
    public func floatingNoticeGlass<S: InsettableShape>(in shape: S) -> some View {
        background(DS.Surface.floatingGlassScrim, in: shape)
            .glassEffect(.regular.tint(DS.Surface.floatingGlassTint), in: shape)
            .overlay(shape.strokeBorder(DS.Surface.floatingGlassRim, lineWidth: DS.Stroke.thin))
            .shadow(
                color: DS.Surface.floatingGlassShadow,
                radius: DS.Surface.floatingGlassShadowRadius,
                y: DS.Surface.floatingGlassShadowY
            )
    }
}

/// 远程文件下载中的顶部加载胶囊（Mac 与 iOS 共用）：复用 `ToastCapsule` 外壳，左侧展示文件卡片同款进度圆环，中间文件名，右侧取消按钮
public struct RemoteDownloadToast: View {
    private let download: RemoteFiles.ActiveDownload
    private let onCancel: (() -> Void)?

    public init(_ download: RemoteFiles.ActiveDownload, onCancel: (() -> Void)? = nil) {
        self.download = download
        self.onCancel = onCancel
    }

    public var body: some View {
        ToastCapsule(
            download.displayName,
            leading: {
                DownloadProgressRing(progress: download.progress ?? 0)
                    .foregroundStyle(.secondary)
                    .frame(width: DS.Avatar.xs, height: DS.Avatar.xs)
            },
            trailing: {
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
        )
    }
}
