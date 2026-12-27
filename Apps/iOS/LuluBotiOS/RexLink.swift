import LuluBotClient
import LuluBotCore
import UIKit

extension EngineSession {
    /// 手机上 Rex App 的地址：Mac 上打开会话后尝试拉起它（Rex 暂无按会话跳转的地址）
    private static let rexAppURL = URL(string: "rex://")!

    /// 在 Mac 上用 Rex 打开指定会话（缺省主会话）或它的子 Agent 的会话，成功后尝试切到手机上的 Rex 并给出轻提示
    func openInRex(_ bot: Bot, threadId: String? = nil, subagentName: String? = nil) {
        Task {
            do {
                try await request(.openInRex(bot, threadId: threadId, subagentName: subagentName))
                let openedOnPhone = await UIApplication.shared.open(Self.rexAppURL)
                toast = openedOnPhone
                    ? L("已在 Rex 中打开", "Opened in Rex")
                    : L("已在 Mac 的 Rex 中打开", "Opened in Rex on Mac")
            } catch {
                toast = L("打开失败：\(error.localizedDescription)", "Failed to open: \(error.localizedDescription)")
            }
        }
    }
}
