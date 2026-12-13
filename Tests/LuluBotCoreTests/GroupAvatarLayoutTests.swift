import Foundation
@testable import LuluBotCore
import Testing

@Suite("群头像拼图布局：覆盖 2 到群成员上限")
struct GroupAvatarLayoutTests {
    /// 头像外缘允许超出群头像圆的比例（2 人、4 人老布局本就略超约 0.6%，肉眼不可见）
    private static let edgeTolerance: CGFloat = 0.01

    @Test("2…maxMembers 人都有布局，成员数与位置数一致，且头像不超出群头像圆")
    func layoutsCoverAllMemberCounts() throws {
        for count in BotGroup.minMembers...BotGroup.maxMembers {
            let layout = try #require(GroupAvatarLayout.layout(memberCount: count), "缺少 \(count) 人布局")
            #expect(layout.offsets.count == count)
            for offset in layout.offsets {
                let reach = (offset.x * offset.x + offset.y * offset.y).squareRoot() + layout.diameter / 2
                #expect(reach <= 0.5 + Self.edgeTolerance, "\(count) 人布局超出圆形边界：\(reach)")
            }
        }
    }

    @Test("菜单栏群头像携带的成员数与群成员上限一致")
    func menuBarCarriesAllMembers() {
        #expect(MenuBarIPC.ConversationItem.maxGroupAvatarMembers == BotGroup.maxMembers)
    }
}
