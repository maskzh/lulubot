import AppKit
import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotKit

/// 远程 server 地址设置，为空连本机
enum RemoteServerSettings {
    /// 远程地址的 UserDefaults 键
    static let addressDefaultsKey = "remoteServerAddress"

    static var address: String? {
        get { UserDefaults.standard.string(forKey: addressDefaultsKey).flatMap { $0.isEmpty ? nil : $0 } }
        set { UserDefaults.standard.set(newValue, forKey: addressDefaultsKey) }
    }

    static var endpoint: EngineEndpoint? {
        address.flatMap { EngineEndpoint.webSocket(parsing: $0, defaultPort: EngineProtocol.defaultPort) }
    }
}

extension RemoteFiles {
    func open(_ url: URL) {
        guard url.isFileURL, isRemote else {
            NSWorkspace.shared.open(url)
            return
        }
        Task { if let local = await fetch(url) { NSWorkspace.shared.open(local) } }
    }

    func reveal(_ url: URL) {
        guard isRemote else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        Task { if let local = await fetch(url) { NSWorkspace.shared.activateFileViewerSelecting([local]) } }
    }
}
