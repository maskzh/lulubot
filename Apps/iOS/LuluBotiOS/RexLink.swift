import LuluBotClient
import LuluBotCore
import UIKit

extension EngineSession {
    /// 手机上 Rex App 的地址：Mac 上打开会话后拉起它（Rex 暂无按会话跳转的地址），没装时静默忽略
    private static let rexAppURL = URL(string: "rex://")!

    /// 在 Mac 上用 Rex 打开 Bot（或它的子 Agent）的会话，成功后切到手机上的 Rex
    func openInRex(_ bot: Bot, subagentName: String? = nil) {
        Task {
            do {
                try await request(.openInRex(bot, subagentName: subagentName))
                await UIApplication.shared.open(Self.rexAppURL)
            } catch {
                toast = L("打开失败：\(error.localizedDescription)", "Failed to open: \(error.localizedDescription)")
            }
        }
    }
}
