import LuluBotCore
import SwiftUI

/// 当前视图树所属服务器连接的制品地址解析器：`artifact://` 仅在所属连接内解析，避免跨服串制品
public struct ArtifactURLResolver: @unchecked Sendable {
    private let resolve: @MainActor (ArtifactReference) -> URL?

    public init(_ resolve: @escaping @MainActor (ArtifactReference) -> URL?) {
        self.resolve = resolve
    }

    /// 把制品引用解析为当前连接可访问的 HTTP 地址
    @MainActor
    public func callAsFunction(_ reference: ArtifactReference) -> URL? {
        resolve(reference)
    }
}

/// 当前视图树所属服务器连接的镜像制品元数据查询器：用于按最新镜像元数据驱动内联图 URL、版本与占位尺寸
public struct ArtifactMetaProvider: @unchecked Sendable {
    private let lookup: @MainActor (String) -> ArtifactMeta?

    public init(_ lookup: @escaping @MainActor (String) -> ArtifactMeta?) {
        self.lookup = lookup
    }

    /// 按制品 ID 查询镜像中的当前元数据（制品已删除时返回 nil）
    @MainActor
    public func callAsFunction(_ id: String) -> ArtifactMeta? {
        lookup(id)
    }
}

extension EnvironmentValues {
    /// 所属连接的制品地址解析器；未注入时无法解析 `artifact://`
    @Entry public var artifactURLResolver: ArtifactURLResolver?
    /// 所属连接的镜像制品元数据查询器；未注入时内联图按缺失占位处理
    @Entry public var artifactMetaProvider: ArtifactMetaProvider?
    /// 所属连接的稳定服务器 ID，用于制品媒体磁盘/内存缓存分区
    @Entry public var artifactServerId: String?
}

/// 内联制品图片的目标引用与版本元数据（由镜像 ArtifactMeta 解析）
public struct ArtifactInlineImageResolution: Equatable, Sendable {
    /// 解析后的目标引用（带当前/指定版本与入口文件或子资源路径）
    public let reference: ArtifactReference
    /// 目标版本的元数据（用于读取宽高占位）
    public let versionInfo: ArtifactVersion

    public init(reference: ArtifactReference, versionInfo: ArtifactVersion) {
        self.reference = reference
        self.versionInfo = versionInfo
    }

    /// 已知宽高时返回原始像素尺寸
    public var pixelSize: CGSize? {
        guard let width = versionInfo.width, let height = versionInfo.height, width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }
}

/// 内联制品图片解析器（Mac 与 iOS 共用）：按镜像元数据存在性与版本驱动 URL 与加载状态
public enum ArtifactInlineImageResolver {
    /// 解析内联图目标引用；meta 缺失、指定版本不存在或入口文件缺失时返回 nil（调用方展示缺失占位并停止加载）
    public static func resolve(reference: ArtifactReference, meta: ArtifactMeta?) -> ArtifactInlineImageResolution? {
        guard let meta else { return nil }
        let targetVersion = reference.version ?? meta.currentVersion
        guard let info = meta.versionInfo(targetVersion) else { return nil }
        let target: ArtifactReference
        if let assetPath = reference.assetPath, !assetPath.isEmpty {
            target = ArtifactReference(id: meta.id, version: targetVersion, assetPath: assetPath)
        } else {
            guard let fileRef = meta.fileReference(version: targetVersion) else { return nil }
            target = fileRef
        }
        return ArtifactInlineImageResolution(reference: target, versionInfo: info)
    }
}
