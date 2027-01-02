import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目信息中的定时任务分组（Mac 与 iOS 共用）：展示本项目全部项目定时任务，支持操作与点击打开对应项目会话
public struct ProjectScheduleSectionView: View {
    let session: EngineSession
    let project: Project
    let onOpenThread: ((String) -> Void)?

    @State private var pendingDelete: BotSchedule?

    private var mirror: EngineMirror { session.mirror }
    private var schedules: [BotSchedule] { mirror.schedules(forProject: project.id) }
    private var isEditable: Bool { project.status == .active }

    public init(session: EngineSession, project: Project, onOpenThread: ((String) -> Void)? = nil) {
        self.session = session
        self.project = project
        self.onOpenThread = onOpenThread
    }

    public var body: some View {
        let items = schedules
        if !items.isEmpty || isEditable {
            Section(L("定时任务", "Scheduled Tasks")) {
                if items.isEmpty {
                    Text(L("暂无定时任务，可在项目会话中让成员创建", "No scheduled tasks. Ask a member to create one in a project session."))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(items) { schedule in
                        scheduleRow(schedule)
                    }
                }
            }
            .alert(
                pendingDelete.map { L("删除定时任务「\($0.name)」？", "Delete scheduled task \"\($0.name)\"?") }
                    ?? L("删除定时任务？", "Delete scheduled task?"),
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                ),
                presenting: pendingDelete
            ) { schedule in
                Button(L("删除", "Delete"), role: .destructive) {
                    pendingDelete = nil
                    session.deleteSchedule(schedule)
                }
                Button(L("取消", "Cancel"), role: .cancel) { pendingDelete = nil }
            } message: { _ in
                Text(L("删除后该定时任务将不再触发，且无法恢复。", "This scheduled task will stop running and cannot be restored."))
            }
        }
    }

    @ViewBuilder
    private func scheduleRow(_ schedule: BotSchedule) -> some View {
        let executor = mirror.bots.first { $0.id == schedule.botId }
        #if os(iOS)
        if isEditable {
            scheduleRowContent(schedule, executor: executor)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(L("删除", "Delete"), role: .destructive) { pendingDelete = schedule }
                    Button(schedule.enabled ? L("暂停", "Pause") : L("启用", "Enable")) {
                        session.toggleScheduleEnabled(schedule)
                    }
                    .tint(DS.SwipeAction.toggle)
                }
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    Button(L("立即执行", "Run Now")) { session.runScheduleNow(schedule) }
                        .tint(DS.SwipeAction.primary)
                }
                .nativeContextActions {
                    MenuModel.sectioned([
                        [
                            .action(title: L("立即执行", "Run Now"), icon: .systemImage("bolt")) {
                                session.runScheduleNow(schedule)
                            },
                            .action(
                                title: schedule.enabled ? L("暂停", "Pause") : L("启用", "Enable"),
                                icon: .systemImage(schedule.enabled ? "pause" : "play")
                            ) {
                                session.toggleScheduleEnabled(schedule)
                            },
                        ],
                        [
                            .action(title: L("删除", "Delete"), icon: .systemImage("trash"), role: .destructive) {
                                pendingDelete = schedule
                            },
                        ],
                    ])
                }
                .help(schedule.statusDetail)
        } else {
            scheduleRowContent(schedule, executor: executor)
                .help(schedule.statusDetail)
        }
        #else
        HStack(spacing: DS.Spacing.sm) {
            scheduleRowContent(schedule, executor: executor)
            if isEditable {
                HStack(spacing: DS.Spacing.xs) {
                    actionButton(
                        systemName: schedule.enabled ? "pause.circle" : "play.circle",
                        accessibilityLabel: schedule.enabled ? L("暂停定时任务", "Pause Schedule") : L("启用定时任务", "Enable Schedule"),
                        help: schedule.enabled ? L("暂停", "Pause") : L("启用", "Enable")
                    ) {
                        session.toggleScheduleEnabled(schedule)
                    }
                    actionButton(
                        systemName: "bolt",
                        accessibilityLabel: L("立即执行", "Run Now"),
                        help: L("立即执行", "Run Now")
                    ) {
                        session.runScheduleNow(schedule)
                    }
                    actionButton(
                        systemName: "trash",
                        accessibilityLabel: L("删除定时任务", "Delete Schedule"),
                        help: L("删除", "Delete")
                    ) {
                        pendingDelete = schedule
                    }
                }
                .fixedSize()
            }
        }
        .help(schedule.statusDetail)
        #endif
    }

    @ViewBuilder
    private func scheduleRowContent(_ schedule: BotSchedule, executor: Bot?) -> some View {
        let thread = schedule.threadId.flatMap { mirror.thread(id: $0) }
        let canOpen = thread != nil && onOpenThread != nil
        if canOpen {
            Button {
                if let thread { onOpenThread?(thread.id) }
            } label: {
                rowInfo(schedule, executor: executor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tint(.primary)
        } else {
            rowInfo(schedule, executor: executor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
    }

    private func rowInfo(_ schedule: BotSchedule, executor: Bot?) -> some View {
        let owner = executor?.name ?? schedule.botId
        return HStack(spacing: DS.Spacing.sm) {
            executorAvatar(executor, fallbackId: schedule.botId)
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                HStack(spacing: DS.Spacing.xs) {
                    Circle()
                        .fill(schedule.statusColor)
                        .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                    Text(schedule.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(schedule.enabled ? .primary : .secondary)
                        .lineLimit(1)
                }
                Text(schedule.statusSubtitle)
                    .font(DS.Typography.compactMeta)
                    .foregroundStyle(schedule.isFailed ? AnyShapeStyle(DS.StatusColor.error) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(owner)，\(schedule.name)，\(schedule.statusSubtitle)")
    }

    @ViewBuilder
    private func executorAvatar(_ executor: Bot?, fallbackId: String) -> some View {
        if let executor {
            BotAvatar(bot: executor, size: DS.Avatar.sm)
        } else {
            Image(systemName: "person.crop.circle")
                .font(.system(size: DS.Avatar.sm))
                .foregroundStyle(.secondary)
                .frame(width: DS.Avatar.sm, height: DS.Avatar.sm)
                .accessibilityLabel(fallbackId)
        }
    }

    #if os(macOS)
    private func actionButton(
        systemName: String,
        accessibilityLabel: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.subheadline)
                .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize, alignment: .center)
                .contentShape(Circle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .hoverIconButton()
        .accessibilityLabel(accessibilityLabel)
        .help(help)
    }
    #endif
}
