import LuluBotClient
import SwiftUI

private struct RemoteFilesKey: EnvironmentKey {
    static let defaultValue: RemoteFiles? = nil
}

/// 当前视图树所属服务器连接的远程文件管理器：
/// 单服旧入口默认回退 `RemoteFiles.shared`；多服由各连接视图通过 `.environment(\.remoteFiles, session.remoteFiles)` 显式注入
extension EnvironmentValues {
    @MainActor
    public var remoteFiles: RemoteFiles {
        get { self[RemoteFilesKey.self] ?? .shared }
        set { self[RemoteFilesKey.self] = newValue }
    }
}
