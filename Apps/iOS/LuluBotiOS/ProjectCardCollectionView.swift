import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 项目列表单张卡片的渲染输入（剥离连接壳后的值用于 Diff 判定，避免无关刷新触发整卡重绘）
struct ProjectCardCollectionEntry {
    /// 跨服务器唯一标识（`serverId|projectId`）
    let id: String
    /// 所属服务器连接（用于打开项目与注入 `RemoteFiles`）
    let connection: ServerConnection<ConversationModels>
    /// 卡片展示数据
    let data: ProjectListItemData
    /// 多服未筛选时显示在元信息末尾的服务器名
    let serverName: String?

    /// 影响卡片视觉内容的指纹，仅在指纹变化时原地 `reconfigureItems`
    struct ContentSnapshot: Equatable {
        let data: ProjectListItemData
        let serverName: String?
    }

    var contentSnapshot: ContentSnapshot {
        ContentSnapshot(data: data, serverName: serverName)
    }
}

/// iOS 项目列表原生集合视图：使用 `UICollectionView` + `UICollectionLayoutListConfiguration(.insetGrouped)`
/// 承载活跃项目卡片与归档入口，通过 `UIBackgroundConfiguration` 提供 `#FCFCFC` 页面底色上的白卡 1px 细描边与原生按压态，
/// 并用 `UIHostingConfiguration` 托管共享的 `ProjectCardView`
struct ProjectCardCollectionView: UIViewControllerRepresentable {
    let entries: [ProjectCardCollectionEntry]
    let archivedCount: Int
    let dynamicTypeSize: DynamicTypeSize
    let onOpenProject: (ServerConnection<ConversationModels>, String) -> Void
    let onOpenArchived: () -> Void
    let contextMenuProvider: (ProjectCardCollectionEntry) -> MenuModel

    func makeUIViewController(context: Context) -> ProjectCardCollectionController {
        ProjectCardCollectionController(
            onOpenProject: onOpenProject,
            onOpenArchived: onOpenArchived,
            contextMenuProvider: contextMenuProvider
        )
    }

    func updateUIViewController(_ controller: ProjectCardCollectionController, context: Context) {
        controller.sync(
            entries: entries,
            archivedCount: archivedCount,
            dynamicTypeSize: dynamicTypeSize,
            onOpenProject: onOpenProject,
            onOpenArchived: onOpenArchived,
            contextMenuProvider: contextMenuProvider
        )
    }
}

/// 项目列表原生控制器：每个项目卡片与归档入口各自占据独立分组 Section，兼顾原生复用、按压高亮与返回跟手消退
@MainActor
final class ProjectCardCollectionController: UIViewController, UICollectionViewDelegate {
    private enum SectionID: Hashable {
        case project(String)
        case archived
    }

    private enum ItemID: Hashable {
        case project(String)
        case archived
    }

    private var onOpenProject: (ServerConnection<ConversationModels>, String) -> Void
    private var onOpenArchived: () -> Void
    private var contextMenuProvider: (ProjectCardCollectionEntry) -> MenuModel

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<SectionID, ItemID>!

    private var entries: [ProjectCardCollectionEntry] = []
    private var entriesById: [String: ProjectCardCollectionEntry] = [:]
    private var renderedSnapshots: [String: ProjectCardCollectionEntry.ContentSnapshot] = [:]
    private var archivedCount = 0
    private var dynamicTypeSize: DynamicTypeSize = .medium

    init(
        onOpenProject: @escaping (ServerConnection<ConversationModels>, String) -> Void,
        onOpenArchived: @escaping () -> Void,
        contextMenuProvider: @escaping (ProjectCardCollectionEntry) -> MenuModel
    ) {
        self.onOpenProject = onOpenProject
        self.onOpenArchived = onOpenArchived
        self.contextMenuProvider = contextMenuProvider
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DS.Surface.pageBackgroundUIColor
        setupCollectionView()
        setupDataSource()
        if !entries.isEmpty || archivedCount > 0 {
            applySnapshot(itemsToReconfigure: [])
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        clearSelectionAlongsideTransition(animated: animated)
    }

    func sync(
        entries: [ProjectCardCollectionEntry],
        archivedCount: Int,
        dynamicTypeSize: DynamicTypeSize,
        onOpenProject: @escaping (ServerConnection<ConversationModels>, String) -> Void,
        onOpenArchived: @escaping () -> Void,
        contextMenuProvider: @escaping (ProjectCardCollectionEntry) -> MenuModel
    ) {
        self.onOpenProject = onOpenProject
        self.onOpenArchived = onOpenArchived
        self.contextMenuProvider = contextMenuProvider

        let typeSizeChanged = self.dynamicTypeSize != dynamicTypeSize
        let archivedCountChanged = self.archivedCount != archivedCount
        let previousSnapshots = renderedSnapshots
        let previousItems = Set(dataSource?.snapshot().itemIdentifiers ?? [])

        self.dynamicTypeSize = dynamicTypeSize
        self.archivedCount = archivedCount
        self.entries = entries
        entriesById = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        renderedSnapshots = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.contentSnapshot) })

        guard dataSource != nil else { return }

        var itemsToReconfigure: [ItemID] = []
        for entry in entries {
            let item = ItemID.project(entry.id)
            if previousItems.contains(item),
               typeSizeChanged || previousSnapshots[entry.id] != entry.contentSnapshot {
                itemsToReconfigure.append(item)
            }
        }
        if archivedCount > 0, previousItems.contains(.archived), typeSizeChanged || archivedCountChanged {
            itemsToReconfigure.append(.archived)
        }
        applySnapshot(itemsToReconfigure: itemsToReconfigure)
    }

    /// 将当前 `entries` 与 `archivedCount` 写入 DiffableDataSource；首次及纯内容刷新不做动画，仅结构变化带动画
    private func applySnapshot(itemsToReconfigure: [ItemID]) {
        guard let dataSource else { return }
        let previousItems = dataSource.snapshot().itemIdentifiers
        var snapshot = NSDiffableDataSourceSnapshot<SectionID, ItemID>()

        for entry in entries {
            let section = SectionID.project(entry.id)
            let item = ItemID.project(entry.id)
            snapshot.appendSections([section])
            snapshot.appendItems([item], toSection: section)
        }

        if archivedCount > 0 {
            snapshot.appendSections([.archived])
            snapshot.appendItems([.archived], toSection: .archived)
        }

        if !itemsToReconfigure.isEmpty {
            snapshot.reconfigureItems(itemsToReconfigure)
        }

        let structureChanged = previousItems != snapshot.itemIdentifiers
        // 空态与首份数据切换不做动画，避免首屏进场卡片错位；仅在已有列表增删重排时做原生动画
        let shouldAnimate = !previousItems.isEmpty && !snapshot.itemIdentifiers.isEmpty && structureChanged
        dataSource.apply(snapshot, animatingDifferences: shouldAnimate)
    }

    // MARK: - 集合视图与数据源装配

    private func setupCollectionView() {
        let layoutConfig = UICollectionViewCompositionalLayoutConfiguration()
        layoutConfig.interSectionSpacing = DS.Spacing.lg

        let layout = UICollectionViewCompositionalLayout(sectionProvider: { _, layoutEnvironment in
            var listConfig = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            listConfig.backgroundColor = DS.Surface.pageBackgroundUIColor
            listConfig.showsSeparators = false
            let section = NSCollectionLayoutSection.list(using: listConfig, layoutEnvironment: layoutEnvironment)
            section.contentInsets = NSDirectionalEdgeInsets(
                top: 0,
                leading: DS.Spacing.xxl,
                bottom: 0,
                trailing: DS.Spacing.xxl
            )
            return section
        }, configuration: layoutConfig)

        let cv = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        cv.translatesAutoresizingMaskIntoConstraints = false
        cv.backgroundColor = DS.Surface.pageBackgroundUIColor
        cv.alwaysBounceVertical = true
        cv.keyboardDismissMode = .interactive
        cv.contentInset = UIEdgeInsets(top: DS.Spacing.md, left: 0, bottom: DS.Spacing.xxxl, right: 0)
        cv.topEdgeEffect.style = .soft
        cv.delegate = self

        view.addSubview(cv)
        NSLayoutConstraint.activate([
            cv.topAnchor.constraint(equalTo: view.topAnchor),
            cv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            cv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            cv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        collectionView = cv
    }

    private func setupDataSource() {
        let projectRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, String> { [weak self] cell, _, id in
            guard let self, let entry = self.entriesById[id] else { return }
            let typeSize = self.dynamicTypeSize
            cell.contentConfiguration = UIHostingConfiguration {
                ProjectCardView(data: entry.data, serverName: entry.serverName)
                    .dynamicTypeSize(typeSize)
                    .environment(\.remoteFiles, entry.connection.session.remoteFiles)
            }
            .margins(.horizontal, DS.Spacing.xl)
            .margins(.vertical, DS.Spacing.lg)
            cell.configurationUpdateHandler = { cell, state in
                Self.applyCardBackground(to: cell, state: state)
            }
        }

        let archivedRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, Void> { [weak self] cell, _, _ in
            guard let self else { return }
            let count = self.archivedCount
            let typeSize = self.dynamicTypeSize
            cell.contentConfiguration = UIHostingConfiguration {
                ArchivedProjectsEntryRow(count: count)
                    .dynamicTypeSize(typeSize)
            }
            .margins(.horizontal, DS.Spacing.xl)
            .margins(.vertical, DS.Spacing.xl)
            cell.configurationUpdateHandler = { cell, state in
                Self.applyCardBackground(to: cell, state: state)
            }
        }

        dataSource = UICollectionViewDiffableDataSource<SectionID, ItemID>(collectionView: collectionView) { collectionView, indexPath, item in
            switch item {
            case .project(let id):
                collectionView.dequeueConfiguredReusableCell(using: projectRegistration, for: indexPath, item: id)
            case .archived:
                collectionView.dequeueConfiguredReusableCell(using: archivedRegistration, for: indexPath, item: ())
            }
        }
    }

    /// 统一原生卡片外观：常规态为白卡（深色 #1C1C1E）+ 细描边，按压与选中态沿用系统 `listCell` 原生高亮色
    private static func applyCardBackground(
        to cell: UICollectionViewCell,
        state: UICellConfigurationState
    ) {
        let base = (cell as? UICollectionViewListCell)?.defaultBackgroundConfiguration() ?? .listCell()
        var background = base.updated(for: state)
        background.cornerRadius = DS.Radius.xl
        background.edgesAddingLayoutMarginsToBackgroundInsets = []
        background.strokeColor = DS.Stroke.subtleBorderUIColor
        background.strokeWidth = DS.Stroke.hairline
        background.strokeOutset = 0
        if !state.isHighlighted && !state.isSelected {
            background.backgroundColor = DS.Surface.groupedCardBackgroundUIColor
            background.backgroundColorTransformer = nil
            background.visualEffect = nil
        }
        cell.backgroundConfiguration = background
    }

    /// 侧滑返回时跟随导航转场手势渐退卡片选中高亮（对齐原生 `UITableViewController.clearsSelectionOnViewWillAppear`）
    private func clearSelectionAlongsideTransition(animated: Bool) {
        guard let selected = collectionView.indexPathsForSelectedItems, !selected.isEmpty else { return }
        guard let coordinator = transitionCoordinator else {
            for indexPath in selected {
                collectionView.deselectItem(at: indexPath, animated: animated)
            }
            return
        }
        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self else { return }
            for indexPath in selected {
                self.collectionView.deselectItem(at: indexPath, animated: true)
            }
        }, completion: { [weak self] context in
            guard let self, context.isCancelled else { return }
            for indexPath in selected {
                self.collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
            }
        })
    }

    // MARK: - UICollectionViewDelegate

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        switch item {
        case .project(let id):
            guard let entry = entriesById[id] else {
                collectionView.deselectItem(at: indexPath, animated: true)
                return
            }
            onOpenProject(entry.connection, entry.data.project.id)
        case .archived:
            collectionView.deselectItem(at: indexPath, animated: true)
            onOpenArchived()
        }
    }

    func collectionView(
        _: UICollectionView,
        contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
        point _: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first,
              let item = dataSource.itemIdentifier(for: indexPath),
              case .project(let id) = item,
              let entry = entriesById[id] else { return nil }
        let model = contextMenuProvider(entry)
        guard !model.isEmpty else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            NativeMenuBuilder.uiMenu(model)
        }
    }
}

/// 列表末尾归档入口行内容（由 `UIHostingConfiguration` 托管）
private struct ArchivedProjectsEntryRow: View {
    let count: Int

    var body: some View {
        HStack(spacing: DS.Spacing.md) {
            Image(systemName: "archivebox")
                .font(.body)
                .foregroundStyle(.secondary)
            Text(L("已归档项目", "Archived Projects"))
                .foregroundStyle(.primary)
            Spacer(minLength: DS.Spacing.xs)
            Text("\(count)")
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
    }
}
