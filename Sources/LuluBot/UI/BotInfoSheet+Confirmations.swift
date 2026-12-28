import LuluBotCore
import SwiftUI

/// Bot 详情 Sheet 内的二次确认弹窗（设为总管 / 切换 Agent / 删除 Bot）：
/// 挂在 Sheet 内容上以嵌套在 Sheet 窗口内呈现，避免误关 Sheet
struct BotInfoSheetConfirmationsModifier: ViewModifier {
    @Binding var pendingMakeLeadBot: Bot?
    @Binding var pendingSwitchAgent: ExternalAgent?
    @Binding var pendingDeleteBot: Bot?
    let onMakeLead: (Bot) -> Void
    let onSwitchAgent: (ExternalAgent) -> Void
    let onDelete: (Bot, Bool) -> Void

    func body(content: Content) -> some View {
        content
            .alert(
                L("将「\(pendingMakeLeadBot?.name ?? "")」设为总管？", "Set \"\(pendingMakeLeadBot?.name ?? "")\" as Lead?"),
                isPresented: Binding(
                    get: { pendingMakeLeadBot != nil },
                    set: { if !$0 { pendingMakeLeadBot = nil } }
                ),
                presenting: pendingMakeLeadBot
            ) { target in
                Button(L("设为总管", "Set as Lead")) {
                    pendingMakeLeadBot = nil
                    onMakeLead(target)
                }
                Button(L("取消", "Cancel"), role: .cancel) { pendingMakeLeadBot = nil }
            } message: { target in
                Text(L("当前总管会转为普通成员，由「\(target.name)」接任总管。", "The current Lead will become a regular member, and \"\(target.name)\" will become the new Lead."))
            }
            .alert(
                L("切换为 \(pendingSwitchAgent?.name ?? "")？", "Switch to \(pendingSwitchAgent?.name ?? "")?"),
                isPresented: Binding(
                    get: { pendingSwitchAgent != nil },
                    set: { if !$0 { pendingSwitchAgent = nil } }
                ),
                presenting: pendingSwitchAgent
            ) { targetAgent in
                Button(L("切换并清空上下文", "Switch & Clear Context")) {
                    pendingSwitchAgent = nil
                    onSwitchAgent(targetAgent)
                }
                Button(L("取消", "Cancel"), role: .cancel) { pendingSwitchAgent = nil }
            } message: { _ in
                Text(L("切换后会清空当前会话的上下文，聊天记录和记忆都会保留。", "Switching the Agent clears the current session's context. Chat history and memory are kept."))
            }
            .alert(
                L("删除「\(pendingDeleteBot?.name ?? "")」？", "Delete \"\(pendingDeleteBot?.name ?? "")\"?"),
                isPresented: Binding(
                    get: { pendingDeleteBot != nil },
                    set: { if !$0 { pendingDeleteBot = nil } }
                ),
                presenting: pendingDeleteBot
            ) { target in
                Button(L("仅删除记录", "Remove Bot Only"), role: .destructive) {
                    pendingDeleteBot = nil
                    onDelete(target, false)
                }
                Button(L("删除并清理目录和记忆", "Delete with Workspace & Memory"), role: .destructive) {
                    pendingDeleteBot = nil
                    onDelete(target, true)
                }
                Button(L("取消", "Cancel"), role: .cancel) { pendingDeleteBot = nil }
            } message: { _ in
                Text(L("可仅移除 Bot，或一并永久删除其文件与记忆。", "Remove only the Bot, or permanently delete its files and memory too."))
            }
    }
}
