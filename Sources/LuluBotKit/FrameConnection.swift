import Foundation
import Network

/// 一条 unix socket 连接：按行收发 JSON 帧（回调都在主队列上）
@MainActor
public final class FrameConnection {
    /// 单次读取的最大字节数
    private static let readChunkSize = 1 << 16

    private let connection: NWConnection
    private let codec = FrameCodec()
    private var buffer = Data()
    private var onReady: (() -> Void)?
    private var onData: ((inout Data) -> Void)?
    private var onClose: (() -> Void)?
    private var isClosed = false

    public init(connection: NWConnection) {
        self.connection = connection
    }

    public static func unix(path: String) -> FrameConnection {
        FrameConnection(connection: NWConnection(to: .unix(path: path), using: .tcp))
    }

    /// 开始收发：连上后回调 `onReady`，收到完整行时用 `onData` 让调用方切帧，断开时回调一次 `onClose`
    public func start(
        onReady: (() -> Void)? = nil,
        onData: @escaping (inout Data) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.onReady = onReady
        self.onData = onData
        self.onClose = onClose
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: self?.onReady?()
                case .failed, .cancelled: self?.close()
                case .waiting: self?.close()
                default: break
                }
            }
        }
        connection.start(queue: .main)
        receive()
    }

    public func send<T: Encodable>(_ value: T) {
        guard !isClosed, let data = try? codec.encode(value) else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard error != nil else { return }
            MainActor.assumeIsolated { self?.close() }
        })
    }

    public func close() {
        guard !isClosed else { return }
        isClosed = true
        connection.cancel()
        onClose?()
        onClose = nil
        onData = nil
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.readChunkSize) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    self.onData?(&self.buffer)
                }
                if isComplete || error != nil {
                    self.close()
                } else {
                    self.receive()
                }
            }
        }
    }
}
