import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 制品页顶栏：居中的当前标题玻璃胶囊（制品或当前筛选类型）与系统权限提示
struct ArtifactsTopBar: View {
    @Bindable var state: AppState
    let context: ChatWindowContext
    let actions: ChatWindowActions

    private var title: String {
        let kind = state.artifactModel.selectedKind
        return kind == .all ? L("制品", "Artifacts") : kind.title
    }

    var body: some View {
        let _ = state.clientPreferences.language
        GlassEffectContainer(spacing: DS.Spacing.md) {
            ZStack {
                Text(title)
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
