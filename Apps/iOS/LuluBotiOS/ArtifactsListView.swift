import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// Artifacts 汇总列表：跨服务器汇总所有网页作品，按更新时间倒序展示，支持搜索、预览、切历史版本、复制链接与删除
struct ArtifactsListView: View {
    /// 图标徽章边长
    private static let iconBadgeSize: CGFloat = 40
    /// 图标徽章圆角
    private static let iconBadgeRadius: CGFloat = 10

    @Bindable var state: MobileState
    let onOpenSettings: () -> Void

    @State private var searchText = ""
    @State private var previewTarget: PreviewTarget?
    @State private var pendingDelete: ArtifactEntry?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isMultiServer: Bool { state.connections.count >= 2 }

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
            let serverName = connection.displayName
            return connection.session.mirror.artifacts.map { meta in
                ArtifactEntry(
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
                || (isMultiServer && entry.serverName.lowercased().contains(query))
        }
    }

    var body: some View {
        let entries = filteredEntries
        List {
            ForEach(entries) { entry in
                rowButton(entry)
            }
        }
        .listStyle(.plain)
        .overlay {
            emptyOverlay(isEmpty: entries.isEmpty)
        }
        .navigationTitle(L("Artifacts", "Artifacts"))
        .toolbarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: onOpenSettings) {
                    Label(L("设置", "Settings"), systemImage: ServerSettingsView.symbolName)
                        .symbolRenderingMode(.monochrome)
                }
                .tint(.primary)
            }
        }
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

    private func rowButton(_ entry: ArtifactEntry) -> some View {
        let meta = entry.meta
        return Button {
            openPreview(entry, version: nil)
        } label: {
            HStack(alignment: .top, spacing: DS.Spacing.lg) {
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

                    HStack(spacing: DS.Spacing.sm) {
                        if let botName = meta.botName, !botName.isEmpty {
                            Label(botName, systemImage: "bubble.left")
                                .lineLimit(1)
                        }
                        if isMultiServer {
                            Text("·")
                            Text(entry.serverName)
                                .lineLimit(1)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, DS.Spacing.xs)
        }
        .tint(.primary)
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
