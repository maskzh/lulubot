import BotDockCore
import SwiftUI

/// Bot 圆形首字头像（按 id 稳定配色）
struct BotAvatar: View {
    let bot: Bot
    var size: CGFloat = 28

    private static let palette: [Color] = [.blue, .purple, .pink, .orange, .teal, .indigo, .green]

    var body: some View {
        let seed = bot.id.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        Circle()
            .fill(Self.palette[seed % Self.palette.count].gradient)
            .overlay {
                if bot.isOnboarding {
                    Image(systemName: "sparkles")
                } else {
                    Text(String(bot.name.prefix(1)).uppercased())
                }
            }
            .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// 头像右下角的运行状态圆点（只在工作中/等待确认时显示，空闲与未启动不打扰）
struct BotStatusBadge: View {
    let state: BotRuntimeState
    let avatarSize: CGFloat

    var body: some View {
        if state == .working || state == .blocked {
            Circle()
                .fill(state.color)
                .frame(width: avatarSize * 0.3, height: avatarSize * 0.3)
                .overlay(Circle().strokeBorder(.background, lineWidth: 1.5))
        }
    }
}

extension BotRuntimeState {
    var color: Color {
        switch self {
        case .idle: return .green
        case .working: return .blue
        case .blocked: return .orange
        case .offline: return .secondary
        }
    }
}

/// 聊天中的时间显示规则（对齐「信息」App）
enum ChatTimeFormat {
    /// 两条消息间隔超过该时长时插入时间分隔
    static let separatorGap: TimeInterval = 30 * 60

    /// 侧边栏短格式：今天显示时刻，昨天显示「昨天」，一周内显示星期，更早显示日期
    static func short(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDateInYesterday(date) {
            return "昨天"
        }
        if let days = calendar.dateComponents([.day], from: date, to: now).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(.dateTime.month(.defaultDigits).day())
    }

    /// 对话内时间分隔：「今天 14:32」「昨天 09:10」「11月20日 周四 09:10」
    static func separator(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "今天 \(time)" }
        if calendar.isDateInYesterday(date) { return "昨天 \(time)" }
        return date.formatted(.dateTime.month().day().weekday(.wide).hour().minute())
    }
}

/// 自动换行的流式布局（用于消息附带的上下文标签）
struct FlowLayout: Layout {
    var alignment: HorizontalAlignment = .leading
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x: CGFloat
            switch alignment {
            case .trailing: x = bounds.maxX - row.width
            case .center: x = bounds.midX - row.width / 2
            default: x = bounds.minX
            }
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: .unspecified)
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.indices.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}

/// 共享的「新建 Bot」菜单项
struct NewBotMenuItems: View {
    let state: AppState

    var body: some View {
        ForEach(AgentEngine.allCases) { engine in
            let creatable = AppState.creatableEngines.contains(engine)
            let installed = engine.isInstalled
            Button {
                state.startConversationalBotCreation(engine: engine)
            } label: {
                if !creatable {
                    Text("\(engine.displayName)（即将支持）")
                } else if !installed {
                    Text("\(engine.displayName)（未找到 \(engine.executableName)）")
                } else {
                    Text(engine.displayName)
                }
            }
            .disabled(!creatable || !installed)
        }
    }
}
