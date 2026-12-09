import LuluBotCore
import SwiftUI

/// 共享的拷贝图标按钮（Mac 与 iOS 共用）：点击写入剪贴板、1.5 秒打勾反馈并在视图消失时自动取消复位任务
public struct CopyIconButton: View {
    public let text: String
    public let size: CGFloat
    public let copyHelp: String

    /// 拷贝成功打勾反馈的保持时长
    private static let copiedFeedbackDuration: Duration = .seconds(1.5)

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    public init(
        text: String,
        size: CGFloat = DS.Control.smallIconButtonSize,
        copyHelp: String = L("拷贝", "Copy")
    ) {
        self.text = text
        self.size = size
        self.copyHelp = copyHelp
    }

    public var body: some View {
        Button {
            copyToPasteboard(text)
            copied = true
            resetTask?.cancel()
            resetTask = Task {
                try? await Task.sleep(for: Self.copiedFeedbackDuration)
                guard !Task.isCancelled else { return }
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.subheadline.weight(copied ? .semibold : .regular))
                .foregroundStyle(copied ? Color.green : Color.secondary)
                .transaction { $0.animation = nil }
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .hoverIconButton()
        .focusable(false)
        .help(copied ? L("已拷贝", "Copied") : copyHelp)
        .accessibilityLabel(copyHelp)
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }
}
