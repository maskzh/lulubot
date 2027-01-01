import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目图标（Mac 与 iOS 共用的独立组件）：连续圆角方块（与 Bot 圆形头像从形状上区分层级）+ 项目名首字，右下角叠负责人小头像角标
public struct ProjectIconTile: View {
    let name: String
    let lead: Bot?
    let size: CGFloat

    public init(name: String, lead: Bot?, size: CGFloat) {
        self.name = name
        self.lead = lead
        self.size = size
    }

    /// 按项目汇总直接构造：名称取项目名，角标取负责人（缺失时回退成员首位）
    public init(overview: ProjectOverview, size: CGFloat) {
        self.init(name: overview.project.name, lead: overview.leadBot, size: size)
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
            .mask {
                // 角标外圈从方块上真镂空，缝隙透出所在行的任意底色（含选中 / 悬停 / 按压态）
                ZStack {
                    Rectangle()
                    if lead != nil {
                        Color.clear.overlay(alignment: .bottomTrailing) {
                            Circle()
                                .frame(width: badgeSize + DS.Avatar.stackedRimWidth * 2, height: badgeSize + DS.Avatar.stackedRimWidth * 2)
                                .offset(x: badgeOverhang, y: badgeOverhang)
                                .blendMode(.destinationOut)
                        }
                    }
                }
                .compositingGroup()
            }
            .overlay(alignment: .bottomTrailing) {
                if let lead {
                    BotAvatar(bot: lead, size: badgeSize)
                        .padding(DS.Avatar.stackedRimWidth)
                        .offset(x: badgeOverhang, y: badgeOverhang)
                }
            }
            .accessibilityHidden(true)
    }

    private var badgeSize: CGFloat { size * ProjectIconGeometry.badgeRatio }
    private var badgeOverhang: CGFloat { size * ProjectIconGeometry.badgeOverhangRatio }
}
