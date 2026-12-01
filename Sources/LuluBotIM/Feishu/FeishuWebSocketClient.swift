import Foundation
import LuluBotCore

/// 飞书 WebSocket 长连接客户端（对齐 oapi-sdk-go/ws 协议：建连、心跳、分片重组、即时 ACK 与指数退避重连）
public actor FeishuWebSocketClient {
    /// 断线重连初始退避时间（秒）
    private static let initialReconnectDelay: TimeInterval = 2
    /// 断线重连最大退避时间（秒）
    private static let maxReconnectDelay: TimeInterval = 60
    /// 未完成分片缓存的最长保留时间（秒）
    private static let chunkTimeoutSeconds: TimeInterval = 15

    private struct ChunkBucket {
        let total: Int
        var parts: [Int: Data]
        let createdAt: Date
    }

    private let api: FeishuAPIClient
    private let session: URLSession
    private var runTask: Task<Void, Never>?
    private var activeSocket: URLSessionWebSocketTask?
    private var pingTask: Task<Void, Never>?
    private var chunkCache: [String: ChunkBucket] = [:]
    private var isStopped = true

    public init(api: FeishuAPIClient, session: URLSession = .shared) {
        self.api = api
        self.session = session
    }

    /// 启动后台长连接循环（自动重连，直至调用 stop）
    public func start(
        onStateChange: @escaping @Sendable (IMConnectionState) -> Void,
        onEventPayload: @escaping @Sendable (Data) -> Void
    ) {
        guard isStopped else { return }
        isStopped = false
        runTask = Task { [weak self] in
            await self?.connectionLoop(onStateChange: onStateChange, onEventPayload: onEventPayload)
        }
    }

    /// 停止长连接并取消重连与心跳
    public func stop() {
        isStopped = true
        pingTask?.cancel()
        pingTask = nil
        runTask?.cancel()
        runTask = nil
        activeSocket?.cancel(with: .normalClosure, reason: nil)
        activeSocket = nil
        chunkCache.removeAll()
    }

    private func connectionLoop(
        onStateChange: @escaping @Sendable (IMConnectionState) -> Void,
        onEventPayload: @escaping @Sendable (Data) -> Void
    ) async {
        var backoff = Self.initialReconnectDelay

        while !isStopped && !Task.isCancelled {
            onStateChange(.connecting)
            do {
                let botInfo = try? await api.fetchBotInfo()
                let endpoint = try await api.fetchWSEndpoint()
                guard !isStopped && !Task.isCancelled else { break }

                let serviceId = Self.extractServiceId(from: endpoint.url)
                let socket = session.webSocketTask(with: endpoint.url)
                activeSocket = socket
                socket.resume()

                onStateChange(.connected(botDisplayName: botInfo?.appName.isEmpty == false ? botInfo?.appName : nil))
                backoff = Self.initialReconnectDelay

                startPingLoop(socket: socket, serviceId: serviceId, interval: endpoint.pingIntervalSeconds)
                try await receiveLoop(socket: socket, onEventPayload: onEventPayload)
            } catch {
                if isStopped || Task.isCancelled { break }
                onStateChange(.failed(error.localizedDescription))
            }

            pingTask?.cancel()
            pingTask = nil
            activeSocket?.cancel(with: .goingAway, reason: nil)
            activeSocket = nil
            chunkCache.removeAll()

            if isStopped || Task.isCancelled { break }
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(Self.maxReconnectDelay, backoff * 2)
        }

        if isStopped {
            onStateChange(.disconnected)
        }
    }

    private func startPingLoop(socket: URLSessionWebSocketTask, serviceId: Int32, interval: TimeInterval) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { break }
                let pingFrame = FeishuFrame(
                    service: serviceId,
                    method: FeishuFrame.methodControl,
                    headers: [FeishuFrameHeader(key: FeishuFrame.headerType, value: FeishuFrame.typePing)]
                )
                do {
                    try await socket.send(.data(pingFrame.encode()))
                } catch {
                    socket.cancel(with: .abnormalClosure, reason: nil)
                    break
                }
                await self?.pruneExpiredChunks()
            }
        }
    }

    private func receiveLoop(
        socket: URLSessionWebSocketTask,
        onEventPayload: @escaping @Sendable (Data) -> Void
    ) async throws {
        while !isStopped && !Task.isCancelled {
            let message = try await socket.receive()
            let binary: Data
            switch message {
            case .data(let data):
                binary = data
            case .string(let text):
                binary = Data(text.utf8)
            @unknown default:
                continue
            }
            guard let frame = try? FeishuFrame.decode(from: binary) else { continue }
            await handleFrame(frame, on: socket, onEventPayload: onEventPayload)
        }
    }

    private func handleFrame(
        _ frame: FeishuFrame,
        on socket: URLSessionWebSocketTask,
        onEventPayload: @escaping @Sendable (Data) -> Void
    ) async {
        // 控制帧（如 pong）：无需业务处理
        if frame.method == FeishuFrame.methodControl {
            return
        }
        guard frame.method == FeishuFrame.methodData else { return }

        let msgType = frame.headerValue(for: FeishuFrame.headerType)
        guard msgType == FeishuFrame.typeEvent else { return }

        let startedAt = Date()
        let fullPayload = reassemblePayload(for: frame)

        // 无论是否分片收齐，先尽快回执 ACK，避免飞书 3 秒超时重试
        let elapsedMs = max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
        var ackFrame = frame
        ackFrame.headers.append(FeishuFrameHeader(key: FeishuFrame.headerBizRT, value: "\(elapsedMs)"))
        ackFrame.payload = Data("{\"code\":200}".utf8)
        try? await socket.send(.data(ackFrame.encode()))

        if let fullPayload {
            onEventPayload(fullPayload)
        }
    }

    /// 处理飞书大数据帧分片重组（sum > 1 时按 message_id 拼接 seq 0..<sum）
    private func reassemblePayload(for frame: FeishuFrame) -> Data? {
        let sum = frame.headerValue(for: FeishuFrame.headerSum).flatMap(Int.init) ?? 1
        let seq = frame.headerValue(for: FeishuFrame.headerSeq).flatMap(Int.init) ?? 0
        guard sum > 1, let msgId = frame.headerValue(for: FeishuFrame.headerMessageId), !msgId.isEmpty else {
            return frame.payload
        }

        var bucket = chunkCache[msgId] ?? ChunkBucket(total: sum, parts: [:], createdAt: Date())
        bucket.parts[seq] = frame.payload
        if bucket.parts.count < sum {
            chunkCache[msgId] = bucket
            return nil
        }

        chunkCache.removeValue(forKey: msgId)
        var combined = Data()
        for idx in 0..<sum {
            if let part = bucket.parts[idx] {
                combined.append(part)
            }
        }
        return combined
    }

    private func pruneExpiredChunks() {
        let now = Date()
        chunkCache = chunkCache.filter { now.timeIntervalSince($0.value.createdAt) <= Self.chunkTimeoutSeconds }
    }

    private static func extractServiceId(from url: URL) -> Int32 {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let raw = components.queryItems?.first(where: { $0.name == "service_id" })?.value,
              let parsed = Int32(raw) else {
            return 0
        }
        return parsed
    }
}
