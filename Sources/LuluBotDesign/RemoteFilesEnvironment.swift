import LuluBotClient
import SwiftUI

private struct RemoteFilesKey: EnvironmentKey {
    static let defaultValue: RemoteFiles? = nil
}

/// 未显式注入时的本机模式兜底实例（不连接任何远程服务器）
private enum RemoteFilesFallback {
    @MainActor static let local = RemoteFiles()
}

/// 当前视图树所属服务器连接的远程文件管理器：
/// 多服由各连接视图通过 `.environment(\.remoteFiles, session.remoteFiles)` 显式注入，未注入时回退本机模式实例
extension EnvironmentValues {
    @MainActor
    public var remoteFiles: RemoteFiles {
        get { self[RemoteFilesKey.self] ?? RemoteFilesFallback.local }
        set { self[RemoteFilesKey.self] = newValue }
    }
}
