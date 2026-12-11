import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 对话区底部（挂在 NSSplitViewItem 的底部附属视图里）：输入框；授权 / 提问时以浮动面板覆盖，等待作答的卡片盖在输入框上
struct ChatComposerPane: View {
    @Bindable var state: AppState
    let context: ChatWindowContext
    let actions: ChatWindowActions

    var body: some View {
        let _ = state.featureSettings.language
        if let target = context.target {
            let pendingBot = state.members(of: target).first { BotInteractionDock.isNeeded(state: state, bot: $0) }
            let blockingSurfaces = state.members(of: target).flatMap(state.pendingBlockingSurfaces(for:))
            Group {
                if let pendingBot {
                    BotInteractionDock(state: state, bot: pendingBot)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    // 输入框始终保留（草稿、焦点不受影响），被卡片盖住时不可点
                    ZStack(alignment: .bottom) {
                        ChatComposerView(
                            state: state,
                            target: target,
                            addMenuToggleTrigger: context.addMenuToggle,
                            onRegionScreenshot: actions.onRegionScreenshot
                        )
                        .opacity(blockingSurfaces.isEmpty ? 1 : 0)
                        .allowsHitTesting(blockingSurfaces.isEmpty)
                        if !blockingSurfaces.isEmpty {
                            BotInteractionDock.frame(
                                BlockingSurfaceDock(surfaces: blockingSurfaces) { state.dismissSurface($0) } onAction: { surface, name, context, data in
                                    state.submitSurfaceAction(surface, actionName: name, context: context, data: data)
                                }
                            )
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                }
            }
            .animation(DS.Motion.standard, value: pendingBot?.id)
            .animation(DS.Motion.standard, value: blockingSurfaces.map(\.id))
            .environment(\.chatFontSize, state.featureSettings.chatFontSize)
        }
    }
}
