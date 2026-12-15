import Foundation
import LuluBotKit

/// 最近的事件帧，供重连补发
struct EventLog {
    /// 缓存事件的字节预算
    static let defaultByteBudget = 8 << 20

    /// 本进程标识
    let epoch = UUID().uuidString
    private let byteBudget: Int
    private(set) var seq = 0
    private var entries: [(seq: Int, data: Data)] = []
    private var head = 0
    private var bytes = 0

    init(byteBudget: Int = defaultByteBudget) {
        self.byteBudget = byteBudget
    }

    var cursor: EventCursor { EventCursor(epoch: epoch, seq: seq) }

    /// 记录事件，返回编码后的帧
    mutating func append(_ event: EngineEvent) -> Data? {
        seq += 1
        guard let data = try? EngineProtocol.encode(ServerFrame.event(event, seq: seq)) else { return nil }
        entries.append((seq, data))
        bytes += data.count
        while bytes > byteBudget, head < entries.count - 1 {
            bytes -= entries[head].data.count
            head += 1
        }
        // 攒够一半再收缩
        if head > entries.count / 2 {
            entries.removeFirst(head)
            head = 0
        }
        return data
    }

    /// `cursor` 之后的事件，补不上为 nil
    func events(after cursor: EventCursor) -> [Data]? {
        guard cursor.epoch == epoch, cursor.seq <= seq else { return nil }
        if cursor.seq == seq { return [] }
        let live = entries[head...]
        guard let first = live.first, first.seq <= cursor.seq + 1 else { return nil }
        return live.filter { $0.seq > cursor.seq }.map(\.data)
    }
}
