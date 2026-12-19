import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 按 Bot 过滤 Artifacts 列表的限定条件（从聊天页「更多」进入时只展示该 Bot 的作品）
struct ArtifactBotFilter: Equatable {
    /// 所属服务器连接标识
    let serverId: String
    /// Bot 标识
    let botId: String
    /// Bot 名称（列表标题与空态文案展示）
    let botName: String
}

/// Artifacts 汇总列表：跨服务器汇总所有网页作品（或按 Bot 过滤），按更新时间倒序展示，支持搜索、预览、切历史版本、复制链接与删除
struct ArtifactsListView: View {
    /// 图标徽章边长
    private static let iconBadgeSize: CGFloat = 40
    /// 图标徽章圆角
    private static let iconBadgeRadius: CGFloat = 10
    /// 列表行内边距（与首页列表对齐）
    private static let rowInsets = EdgeInsets(top: DS.Spacing.lg, leading: DS.Spacing.xxl, bottom: DS.Spacing.lg, trailing: DS.Spacing.xxl)

    @Bindable var state: MobileState
    let filter: ArtifactBotFilter?
    let onOpenSettings: () -> Void

    @State private var searchText = ""
    @State private var previewTarget: PreviewTarget?
    @State private var pendingDelete: ArtifactEntry?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 是否在行副标题里展示服务器名（按 Bot 限定时只来自单台服务器，不展示）
    private var showsServerName: Bool { filter == nil && state.connections.count >= 2 }

    /// 跨服务器汇总条目
    private struct ArtifactEntry: Identifiable {
        let id: String
        let serverId: String
        let serverName: String
        let connection: ServerConnection<ConversationModels>
        let meta: ArtifactMeta
    }

    /// 预览弹窗目标（支持指定历史版本）
    private struct PreviewTarget: Identifiable {
        let id: String
        let reference: ArtifactReference
        let url: URL
    }

    /// 跨服务器汇总后的全量作品（按最近更新时间倒序）
    private var allEntries: [ArtifactEntry] {
        state.connections.flatMap { connection in
            if let filter, connection.id != filter.serverId { return [ArtifactEntry]() }
            let serverName = connection.displayName
            return connection.session.mirror.artifacts.compactMap { meta in
                if let filter {
                    // 优先按 botId 精确匹配；历史数据缺 botId 时退回按 botName 匹配
                    let matches = meta.botId.map { $0 == filter.botId } ?? (meta.botName == filter.botName)
                    guard matches else { return nil }
                }
                return ArtifactEntry(
                    id: "\(connection.id)::\(meta.id)",
                    serverId: connection.id,
                    serverName: serverName,
                    connection: connection,
                    meta: meta
                )
            }
        }
        .sorted { $0.meta.updatedAt > $1.meta.updatedAt }
    }

    /// 按搜索关键词过滤后的作品列表
    private var filteredEntries: [ArtifactEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return allEntries }
        return allEntries.filter { entry in
            entry.meta.title.lowercased().contains(query)
                || entry.meta.id.lowercased().contains(query)
                || (entry.meta.description?.lowercased().contains(query) ?? false)
                || (entry.meta.botName?.lowercased().contains(query) ?? false)
                || (showsServerName && entry.serverName.lowercased().contains(query))
        }
    }

    var body: some View {
        let entries = filteredEntries
        List {
            ForEach(entries) { entry in
                rowButton(entry, isFirst: entry.id == entries.first?.id)
            }
        }
        .listStyle(.plain)
        .overlay {
            emptyOverlay(isEmpty: entries.isEmpty)
        }
        .navigationTitle(filter.map { L("\($0.botName) 的应用", "\($0.botName) Artifacts") } ?? L("应用", "Artifacts"))
        .toolbarTitleDisplayMode(.inline)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: L("搜索标题、描述或 Bot", "Search title, description, or Bot")
        )
        .sheet(item: $previewTarget) { target in
            ArtifactViewerContent(
                reference: target.reference,
                url: target.url,
                onClose: { previewTarget = nil }
            )
            .dynamicTypeSize(dynamicTypeSize)
            .presentationDragIndicator(.visible)
        }
        .alert(
            L("删除 Artifact？", "Delete Artifact?"),
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { entry in
            Button(L("删除", "Delete"), role: .destructive) {
                entry.connection.session.perform(.deleteArtifact(id: entry.meta.id))
                pendingDelete = nil
            }
            Button(L("取消", "Cancel"), role: .cancel) {
                pendingDelete = nil
            }
        } message: { entry in
            Text(L("将永久删除「\(entry.meta.title)」及其全部历史版本。", "Permanently delete \"\(entry.meta.title)\" and all its versions."))
        }
    }

    private func rowButton(_ entry: ArtifactEntry, isFirst: Bool) -> some View {
        let meta = entry.meta
        let subtitleParts: [String] = [
            meta.botName?.trimmingCharacters(in: .whitespacesAndNewlines),
            showsServerName ? entry.serverName : nil,
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return Button {
            openPreview(entry, version: nil)
        } label: {
            HStack(alignment: .center, spacing: DS.Spacing.lg) {
                RoundedRectangle(cornerRadius: Self.iconBadgeRadius, style: .continuous)
                    .fill(BrandTheme.accent.opacity(0.14))
                    .frame(width: Self.iconBadgeSize, height: Self.iconBadgeSize)
                    .overlay {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(BrandTheme.accent)
                    }

                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.sm) {
                        Text(meta.title)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text("v\(meta.currentVersion)")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(BrandTheme.accent)
                            .padding(.horizontal, DS.Spacing.xs)
                            .padding(.vertical, 2)
                            .background(BrandTheme.accent.opacity(0.12), in: Capsule())

                        Spacer(minLength: DS.Spacing.xs)

                        Text(meta.updatedAt, format: .relative(presentation: .named))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }

                    if let desc = meta.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                        Text(desc)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    if !subtitleParts.isEmpty {
                        Text(subtitleParts.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .tint(.primary)
        .listRowInsets(Self.rowInsets)
        .listRowSeparator(.hidden, edges: isFirst ? .top : [])
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                pendingDelete = entry
            } label: {
                Label(L("删除", "Delete"), systemImage: "trash")
            }
        }
        .contextMenu {
            Button {
                openPreview(entry, version: nil)
            } label: {
                Label(L("打开预览", "Open Preview"), systemImage: "safari")
            }

            if meta.versions.count > 1 {
                Menu {
                    ForEach(meta.versions.sorted { $0.version > $1.version }, id: \.version) { item in
                        Button {
                            openPreview(entry, version: item.version)
                        } label: {
                            Text("v\(item.version) · \(item.createdAt.formatted(date: .abbreviated, time: .shortened))")
                        }
                    }
                } label: {
                    Label(L("历史版本", "Version History"), systemImage: "clock.arrow.circlepath")
                }
            }

            Button {
                UIPasteboard.general.string = meta.canonicalURLString
                entry.connection.session.toast = L("已复制 Artifact 链接", "Artifact link copied")
            } label: {
                Label(L("复制链接", "Copy Link"), systemImage: "link")
            }

            Divider()

            Button(role: .destructive) {
                pendingDelete = entry
            } label: {
                Label(L("删除", "Delete"), systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func emptyOverlay(isEmpty: Bool) -> some View {
        if state.connections.isEmpty {
            ContentUnavailableView {
                Label(L("未连接服务器", "Not Connected"), systemImage: ServerSettingsView.symbolName)
            } description: {
                Text(L("前往设置连接一台电脑后，这里会汇总所有 Artifacts。", "Connect a computer in Settings to see all Artifacts here."))
            } actions: {
                Button(L("去设置", "Open Settings"), action: onOpenSettings)
                    .buttonStyle(.borderedProminent)
            }
        } else if isEmpty {
            if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else if let filter {
                ContentUnavailableView(
                    L("暂无 Artifacts", "No Artifacts"),
                    systemImage: "square.grid.2x2",
                    description: Text(L("\(filter.botName) 还没有生成过可交互网页或报告。", "\(filter.botName) hasn't created any artifacts yet."))
                )
            } else {
                ContentUnavailableView(
                    L("暂无 Artifacts", "No Artifacts"),
                    systemImage: "square.grid.2x2",
                    description: Text(L("让 Bot 生成可交互网页、原型或可视化报告后，会自动汇总到这里。", "Interactive web apps, prototypes, and reports created by Bots will appear here."))
                )
            }
        }
    }

    private func openPreview(_ entry: ArtifactEntry, version: Int?) {
        let ref = ArtifactReference(id: entry.meta.id, version: version)
        guard let url = entry.connection.session.resolveArtifactHTTPURL(for: ref) else {
            entry.connection.session.toast = L("无法打开预览：服务端地址未就绪", "Can't open preview: server address unavailable")
            return
        }
        previewTarget = PreviewTarget(id: "\(entry.id)::\(version ?? 0)", reference: ref, url: url)
    }
}
