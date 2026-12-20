import AppIntents
import SwiftUI
import WidgetKit

@main
struct LuluBotWidgets: WidgetBundle {
    var body: some Widget {
        OpenConversationControl()
    }
}

/// 控制中心控件：选一个 Bot，点按打开 App 直接进入它的对话
struct OpenConversationControl: ControlWidget {
    /// 控件标识
    static let kind = "com.maskzh.LuluBot.iOS.openConversation"

    var body: some ControlWidgetConfiguration {
        AppIntentControlConfiguration(kind: Self.kind, intent: OpenConversationIntent.self) { configuration in
            ControlWidgetButton(action: configuration) {
                // 控制中心只接受符号图标：用鹿鹿剪影的自定义 SF Symbol 代替通用气泡
                Label(configuration.conversation?.name ?? "Lulu Bot", image: "FawnGlyph")
            }
        }
        .displayName("打开 Bot")
        .description("点按直接进入选定 Bot 的对话")
        .promptsForUserConfiguration()
    }
}
