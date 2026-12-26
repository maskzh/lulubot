import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 输入框实际宽度（由 ChatShell 布局时回写）：
/// NSHostingView 的 intrinsicContentSize 不带宽度约束，多行文字会按单行算高，窗口较窄时卡片底部被裁
@MainActor
@Observable
final class ComposerWidth {
    var value: CGFloat = 0
}

/// 对话区底部（挂在 NSSplitViewItem 的底部附属视图里）：输入框；授权 / 提问时以浮动面板覆盖，等待作答的卡片盖在输入框上
struct ChatComposerPane: View {
    @Bindable var state: AppState
    let context: ChatWindowContext
    let actions: ChatWindowActions
    let width: ComposerWidth

    var body: some View {
        let _ = state.clientPreferences.language
        if let target = context.target, let connection = context.connection {
            let mirror = connection.session.mirror
            if mirror.isReadOnlyProjectThread(target.thread.id) {
                // 已归档项目只读：隐藏输入框
                EmptyView()
            } else {
                composerBody(target: target, connection: connection, mirror: mirror)
            }
        }
    }

    @ViewBuilder
    private func composerBody(target: ChatTarget, connection: MacConnection, mirror: EngineMirror) -> some View {
            let threadId = target.thread.id
            let pendingBot = BotInteractionDock.isNeeded(connection: connection, threadId: threadId) ? target.bot : nil
            let blockingSurfaces = mirror.pendingBlockingSurfaces(forThread: threadId)
            Group {
                if let pendingBot {
                    BotInteractionDock(state: state, connection: connection, bot: pendingBot, threadId: threadId)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    // 输入框始终保留（草稿、焦点不受影响），被卡片盖住时不可点
                    ZStack(alignment: .bottom) {
                        ChatComposerView(
                            state: state,
                            context: context,
                            addMenuToggleTrigger: context.addMenuToggle
                        )
                        .opacity(blockingSurfaces.isEmpty ? 1 : 0)
                        .allowsHitTesting(blockingSurfaces.isEmpty)
                        if !blockingSurfaces.isEmpty {
                            BotInteractionDock.frame(
                                BlockingSurfaceDock(surfaces: blockingSurfaces) {
                                    state.dismissSurface($0, on: connection)
                                } onAction: { surface, name, actionContext, data in
                                    state.submitSurfaceAction(surface, actionName: name, context: actionContext, data: data, on: connection)
                                }
                            )
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                }
            }
            .animation(DS.Motion.standard, value: pendingBot?.id)
            .animation(DS.Motion.standard, value: blockingSurfaces.map(\.id))
            .environment(\.chatFontSize, state.clientPreferences.chatFontSize)
            .environment(\.remoteFiles, connection.session.remoteFiles)
            // 按实际宽度定宽，intrinsic 高度才按真实换行计算
            .frame(width: width.value > 0 ? width.value : nil)
    }
}

/// 录音浮层（挂在输入框上方的独立浮动宿主里，不占输入区布局）：只在当前会话正在录音时显示
struct ChatVoiceHUDPane: View {
    let state: AppState
    let context: ChatWindowContext

    var body: some View {
        let isRecording = context.target.map { state.voiceInput.isRecording($0.id) } ?? false
        VStack {
            if isRecording {
                VoiceRecordingHUD(hold: state.voiceInput.hold, levels: state.voiceInput.levels) {
                    state.voiceInput.cancel()
                }
            }
        }
        .padding(.bottom, DS.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(DS.Motion.quick, value: isRecording)
    }
}
