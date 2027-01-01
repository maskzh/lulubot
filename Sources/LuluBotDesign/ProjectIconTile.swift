import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目图标（Mac 与 iOS 共用的独立组件）：连续圆角方块（与 Bot 圆形头像从形状上区分层级）+ 项目名首字，右下角叠负责人小头像角标
public struct ProjectIconTile: View {
    let name: String
    let lead: Bot?
    let size: CGFloat
    /// 角标描边色（与所在行底色一致，让角标与方块之间留出缝隙）
    let rimColor: Color

    public init(name: String, lead: Bot?, size: CGFloat, rimColor: Color) {
        self.name = name
        self.lead = lead
        self.size = size
        self.rimColor = rimColor
    }

    /// 按项目汇总直接构造：名称取项目名，角标取负责人（缺失时回退成员首位）
    public init(overview: ProjectOverview, size: CGFloat, rimColor: Color) {
        self.init(name: overview.project.name, lead: overview.leadBot, size: size, rimColor: rimColor)
    }

    public var body: some View {
        RoundedRectangle(cornerRadius: size * ProjectIconGeometry.cornerRatio, style: .continuous)
            .fill(DS.Surface.iconTileFill)
            .overlay {
                Text(ProjectIconGeometry.initial(of: name))
                    .font(.system(size: size * ProjectIconGeometry.glyphRatio, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .frame(width: size, height: size)
            .overlay(alignment: .bottomTrailing) {
                if let lead {
                    BotAvatar(bot: lead, size: size * ProjectIconGeometry.badgeRatio)
                        .padding(DS.Avatar.stackedRimWidth)
                        .background(rimColor, in: Circle())
                        .offset(x: size * ProjectIconGeometry.badgeOverhangRatio, y: size * ProjectIconGeometry.badgeOverhangRatio)
                }
            }
            .accessibilityHidden(true)
    }
}
