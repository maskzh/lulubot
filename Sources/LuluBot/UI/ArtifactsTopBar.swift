import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 制品页顶栏：居中的「制品」玻璃胶囊与系统权限提示
struct ArtifactsTopBar: View {
    @Bindable var state: AppState
    let context: ChatWindowContext
    let actions: ChatWindowActions

    var body: some View {
        let _ = state.clientPreferences.language
        GlassEffectContainer(spacing: DS.Spacing.md) {
            ZStack {
                Text(L("制品", "Artifacts"))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, DS.Spacing.xl)
                    .frame(height: WindowLayout.controlHeight)
                    .glassEffect(.regular, in: .capsule)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: DS.Spacing.md) {
                    Spacer(minLength: 0)
                    if !state.missingPermissions.isEmpty {
                        TopBarPermissionButton(action: actions.onShowPermissions)
                    }
                }
            }
        }
        .modifier(ChatTopBarChrome(context: context))
    }
}
