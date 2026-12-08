import Foundation
import LuluBotCore
import NIOCore
import NIOHTTP1

/// 托管 `/a/<id>/...` 静态网页作品的 SwiftNIO HTTP 处理器：
/// - 复用 WebSocket 同端口（本机 127.0.0.1 与 Tailnet HTTPS 443 自动共用，不新增端口）；
/// - 施加严格 CSP 沙箱（无 allow-same-origin、connect-src 'none'），彻底隔离同端口无鉴权的 `/v1` WebSocket；
/// - 非 `/a/` 路径仍返回 426 Upgrade Required，保持既有协议契约。
final class ArtifactHTTPHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    /// 沙箱响应安全策略：独立不透明源（不含 allow-same-origin）+ 禁止一切 fetch/XHR/WebSocket 外连
    static let sandboxCSP = "sandbox allow-scripts allow-downloads allow-popups allow-forms; default-src 'unsafe-inline' 'unsafe-eval' data: blob: http: https:; connect-src 'none'; form-action 'none';"

    private let store: ArtifactStore?
    private var pendingHead: HTTPRequestHead?
    private var isClosing = false

    init(store: ArtifactStore?) {
        self.store = store
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !isClosing else { return }
        switch unwrapInboundIn(data) {
        case .head(let head):
            pendingHead = head
        case .body:
            break
        case .end:
            guard let head = pendingHead else { return }
            pendingHead = nil
            respond(to: head, on: context)
        }
    }

    private func respond(to head: HTTPRequestHead, on context: ChannelHandlerContext) {
        let rawPath = head.uri.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? head.uri
        guard let store, rawPath.hasPrefix(ArtifactReference.httpPrefix) else {
            writeEmpty(status: .upgradeRequired, on: context)
            return
        }
        guard head.method == .GET || head.method == .HEAD else {
            writeEmpty(status: .methodNotAllowed, on: context)
            return
        }

        let isHead = head.method == .HEAD
        let decodedPath = rawPath.removingPercentEncoding ?? rawPath
        let tail = String(decodedPath.dropFirst(ArtifactReference.httpPrefix.count))
        let hasTrailingSlash = decodedPath.hasSuffix("/")
        let segments = tail.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        guard let id = segments.first, ArtifactStore.isValidId(id) else {
            writeText("Invalid artifact ID", status: .badRequest, on: context, headOnly: isHead)
            return
        }

        // `/a/<id>` 规范化重定向到 `/a/<id>/`，确保页面内相对路径资源正确解析
        if segments.count == 1 && !hasTrailingSlash {
            writeRedirect(to: "/a/\(id)/", on: context)
            return
        }

        var remaining = Array(segments.dropFirst())
        var version: Int?
        if let first = remaining.first,
           first.hasPrefix("v"),
           first.count > 1,
           let parsedVersion = Int(first.dropFirst()),
           parsedVersion > 0 {
            version = parsedVersion
            remaining.removeFirst()
            if remaining.isEmpty && !hasTrailingSlash {
                writeRedirect(to: "/a/\(id)/v\(parsedVersion)/", on: context)
                return
            }
        }

        let assetPath = remaining.isEmpty ? nil : remaining.joined(separator: "/")
        if let assetPath, !ArtifactStore.isSafeRelativePath(assetPath) {
            writeText("Forbidden path", status: .badRequest, on: context, headOnly: isHead)
            return
        }

        do {
            let (fileURL, mimeType) = try store.resolveFile(id: id, version: version, relativePath: assetPath)
            let bytes = try Data(contentsOf: fileURL)
            writePayload(bytes, mimeType: mimeType, status: .ok, on: context, headOnly: isHead)
        } catch let err as ArtifactStore.StoreError {
            switch err {
            case .invalidId, .invalidPath:
                writeText(err.localizedDescription, status: .badRequest, on: context, headOnly: isHead)
            default:
                writeText(err.localizedDescription, status: .notFound, on: context, headOnly: isHead)
            }
        } catch {
            writeText("Not Found", status: .notFound, on: context, headOnly: isHead)
        }
    }

    private func writeRedirect(to location: String, on context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Location", value: location)
        headers.add(name: "Content-Length", value: "0")
        headers.add(name: "Connection", value: "close")
        let head = HTTPResponseHead(version: .http1_1, status: .movedPermanently, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        finishAndClose(on: context)
    }

    private func writeEmpty(status: HTTPResponseStatus, on context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: "0")
        headers.add(name: "Connection", value: "close")
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        finishAndClose(on: context)
    }

    private func writeText(_ message: String, status: HTTPResponseStatus, on context: ChannelHandlerContext, headOnly: Bool) {
        writePayload(Data(message.utf8), mimeType: "text/plain; charset=utf-8", status: status, on: context, headOnly: headOnly)
    }

    private func writePayload(
        _ data: Data,
        mimeType: String,
        status: HTTPResponseStatus,
        on context: ChannelHandlerContext,
        headOnly: Bool
    ) {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: mimeType)
        headers.add(name: "Content-Length", value: String(data.count))
        headers.add(name: "Content-Security-Policy", value: Self.sandboxCSP)
        headers.add(name: "X-Content-Type-Options", value: "nosniff")
        headers.add(name: "Referrer-Policy", value: "no-referrer")
        headers.add(name: "Cache-Control", value: "no-store")
        headers.add(name: "Connection", value: "close")

        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        if !headOnly, !data.isEmpty {
            var buffer = context.channel.allocator.buffer(capacity: data.count)
            buffer.writeBytes(data)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        }
        finishAndClose(on: context)
    }

    private func finishAndClose(on context: ChannelHandlerContext) {
        isClosing = true
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            channel.close(promise: nil)
        }
    }
}
