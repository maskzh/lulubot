import Foundation
import LuluBotKit

/// 最近广播过的事件（已编码的帧），供断线重连的客户端补发；超出字节预算时丢弃最早的
struct EventLog {
    /// 缓存事件的字节预算
    static let defaultByteBudget = 8 << 20

    /// 本进程的标识，server 重启后旧位置一律补不上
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

    /// 记下一条事件，返回编好的帧
    mutating func append(_ event: EngineEvent) -> Data? {
        seq += 1
        guard let data = try? JSONEncoder().encode(ServerFrame.event(event, seq: seq)) else { return nil }
        entries.append((seq, data))
        bytes += data.count
        while bytes > byteBudget, head < entries.count - 1 {
            bytes -= entries[head].data.count
            head += 1
        }
        // 丢弃的条目攒够一半再整体收缩，避免每次移动数组
        if head > entries.count / 2 {
            entries.removeFirst(head)
            head = 0
        }
        return data
    }

    /// `cursor` 之后的全部事件；位置不属于本进程或已被丢弃时为 nil
    func events(after cursor: EventCursor) -> [Data]? {
        guard cursor.epoch == epoch, cursor.seq <= seq else { return nil }
        if cursor.seq == seq { return [] }
        let live = entries[head...]
        guard let first = live.first, first.seq <= cursor.seq + 1 else { return nil }
        return live.filter { $0.seq > cursor.seq }.map(\.data)
    }
}
