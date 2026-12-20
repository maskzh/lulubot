import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 通用设置里的语音转文字提供商单选：各提供商的连接与密钥在「集成」的 DeepSeek / Magpie 扩展里配置
struct SpeechToTextSection: View {
    @Bindable var state: AppState

    private var provider: SpeechToTextProvider { state.serverSettings.speechToTextProvider }

    private func providerTitle(_ provider: SpeechToTextProvider) -> String {
        switch provider {
        case .deepseek: return "DeepSeek"
        case .magpie: return "Magpie"
        }
    }

    private var selectedExtensionEnabled: Bool {
        switch provider {
        case .deepseek: return state.serverSettings.deepseekEnabled
        case .magpie: return state.serverSettings.magpieEnabled
        }
    }

    var body: some View {
        Section {
            Picker(L("提供商", "Provider"), selection: Binding(
                get: { provider },
                set: { next in
                    var updated = state.serverSettings
                    updated.speechToTextProvider = next
                    state.updateServerSettings(updated)
                }
            )) {
                ForEach(SpeechToTextProvider.allCases) { option in
                    Text(providerTitle(option)).tag(option)
                }
            }
        } header: {
            Text(L("语音转文字", "Speech to Text"))
        } footer: {
            if selectedExtensionEnabled {
                Text(L("长按说话使用所选提供商。", "Hold-to-talk uses the selected provider."))
            } else {
                Text(L("\(providerTitle(provider)) 扩展未启用，请在 设置 → 集成 中启用。", "The \(providerTitle(provider)) extension is off. Enable it in Settings → Integrations."))
            }
        }
    }
}
