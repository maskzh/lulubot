import LuluBotCore
import SwiftUI

/// Bot 详情弹框中的原生定时任务区块（视觉对齐运行中子 Agent 区块）
struct BotScheduleSectionView: View {
    let bot: Bot
    @Bindable var state: AppState

    /// 状态圆点直径（与子 Agent 行状态点一致）
    private static let statusDotSize: CGFloat = 7

    var body: some View {
        let items = state.schedules(for: bot)
        if !items.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                Text(L("定时任务（\(items.count)）", "Scheduled Tasks (\(items.count))"))
                    .font(DS.Typography.sectionHeader)
                    .foregroundStyle(.secondary)

                ForEach(items) { schedule in
                    scheduleRow(schedule)
                }
            }
        }
    }

    private func scheduleRow(_ schedule: BotSchedule) -> some View {
        HStack(alignment: .top, spacing: DS.Spacing.md) {
            Circle()
                .fill(statusDotColor(for: schedule))
                .frame(width: Self.statusDotSize, height: Self.statusDotSize)
                .padding(.top, 5)

            VStack(alignment: .leading, spacing: 2) {
                Text(schedule.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(schedule.enabled ? .primary : .secondary)
                    .lineLimit(1)

                HStack(spacing: DS.Spacing.xs) {
                    Text(ruleLabel(for: schedule))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(nextFireLabel(for: schedule))
                        .font(.caption2)
                        .foregroundStyle(schedule.enabled ? .secondary : .tertiary)
                        .lineLimit(1)
                }

                if let meta = runMetaLabel(for: schedule) {
                    Text(meta.text)
                        .font(.caption2)
                        .foregroundStyle(meta.isError ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary))
                        .lineLimit(1)
                        .help(meta.help ?? meta.text)
                }
            }

            Spacer(minLength: DS.Spacing.xs)

            HStack(spacing: DS.Spacing.xs) {
                Button {
                    state.toggleScheduleEnabled(schedule)
                } label: {
                    Image(systemName: schedule.enabled ? "pause.circle" : "play.circle")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .hoverTextButton()
                .accessibilityLabel(schedule.enabled ? L("暂停定时任务", "Pause Schedule") : L("启用定时任务", "Enable Schedule"))
                .help(schedule.enabled ? L("暂停", "Pause") : L("启用", "Enable"))

                Button {
                    state.runScheduleNow(schedule)
                } label: {
                    Image(systemName: "bolt")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .hoverTextButton()
                .accessibilityLabel(L("立即执行", "Run Now"))
                .help(L("立即执行", "Run Now"))

                Button {
                    state.deleteSchedule(schedule)
                } label: {
                    Image(systemName: "trash")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .hoverTextButton()
                .accessibilityLabel(L("删除定时任务", "Delete Schedule"))
                .help(L("删除", "Delete"))
            }
            .padding(.top, 1)
        }
    }

    private func statusDotColor(for schedule: BotSchedule) -> Color {
        if case .failed = schedule.lastStatus {
            return .orange
        }
        return schedule.enabled ? BrandTheme.accent : Color.secondary.opacity(0.45)
    }

    private func ruleLabel(for schedule: BotSchedule) -> String {
        switch schedule.kind {
        case .cron(let expr):
            return expr
        case .once(let date):
            return L("单次 ", "Once ") + shortTime(date)
        }
    }

    private func nextFireLabel(for schedule: BotSchedule) -> String {
        guard schedule.enabled else { return L("已暂停", "Paused") }
        guard let next = schedule.nextFireAt else { return L("无下次", "No next run") }
        return L("下次 ", "Next ") + shortTime(next)
    }

    private func runMetaLabel(for schedule: BotSchedule) -> (text: String, isError: Bool, help: String?)? {
        var parts: [String] = []
        if schedule.fireCount > 0 || schedule.maxRuns != nil {
            if let maxRuns = schedule.maxRuns {
                parts.append(L("已执行 \(schedule.fireCount)/\(maxRuns) 次", "\(schedule.fireCount)/\(maxRuns) runs"))
            } else {
                parts.append(L("已执行 \(schedule.fireCount) 次", "\(schedule.fireCount) runs"))
            }
        }
        if let lastFiredAt = schedule.lastFiredAt {
            switch schedule.lastStatus {
            case .failed(let message):
                parts.append(L("上次失败 \(shortTime(lastFiredAt))", "Failed \(shortTime(lastFiredAt))"))
                return (parts.joined(separator: " · "), true, message)
            case .triggered, nil:
                parts.append(L("上次 \(shortTime(lastFiredAt))", "Last \(shortTime(lastFiredAt))"))
            }
        }
        guard !parts.isEmpty else { return nil }
        return (parts.joined(separator: " · "), false, nil)
    }

    private func shortTime(_ date: Date) -> String {
        let calendar = Calendar.current
        let locale = L10n.locale
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
        if calendar.isDateInToday(date) {
            return time
        }
        if calendar.isDateInTomorrow(date) {
            return L("明天 \(time)", "Tomorrow \(time)")
        }
        if calendar.isDateInYesterday(date) {
            return L("昨天 \(time)", "Yesterday \(time)")
        }
        return date.formatted(Date.FormatStyle().month(.twoDigits).day(.twoDigits).hour().minute().locale(locale))
    }
}
