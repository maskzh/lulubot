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

extension EnvironmentValues {
    /// 所属连接的制品地址解析器；未注入时无法解析 `artifact://`
    @Entry public var artifactURLResolver: ArtifactURLResolver?
}
