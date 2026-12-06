import Foundation
import NIOConcurrencyHelpers

/// 探测后台服务：并发尝试 WebSocket 握手，在时限内握手成功的地址即可用（iOS 内置 Tailscale 据此列出 tailnet 上的 Lulu Bot）
public enum ServerProbe {
    /// 能完成握手的地址，保持传入顺序
    public static func reachable(_ endpoints: [EngineEndpoint], timeout: Duration) async -> [EngineEndpoint] {
        let reachable = await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, endpoint) in endpoints.enumerated() {
                group.addTask { (index, await probe(endpoint, timeout: timeout)) }
            }
            var indices = Set<Int>()
            for await (index, ok) in group where ok { indices.insert(index) }
            return indices
        }
        return endpoints.indices.filter(reachable.contains).map { endpoints[$0] }
    }

    /// 单个地址：握手成功即断开返回 true；超时直接返回 false，不等连不上的连接自己失败
    private static func probe(_ endpoint: EngineEndpoint, timeout: Duration) async -> Bool {
        await withCheckedContinuation { continuation in
            let result = NIOLockedValueBox<CheckedContinuation<Bool, Never>?>(continuation)
            let finish: @Sendable (Bool) -> Void = { ok in
                result.withLockedValue { pending in
                    pending?.resume(returning: ok)
                    pending = nil
                }
            }
            Task {
                guard let connection = try? await FrameConnection.connect(to: endpoint) else { return finish(false) }
                await connection.close()
                finish(true)
            }
            Task {
                try? await Task.sleep(for: timeout)
                finish(false)
            }
        }
    }
}
