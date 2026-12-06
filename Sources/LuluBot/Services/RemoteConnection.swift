import AppKit
import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotKit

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
