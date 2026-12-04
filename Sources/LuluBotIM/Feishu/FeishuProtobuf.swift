import Foundation

/// 飞书长连接二进制帧头（pbbp2.Header）
public struct FeishuFrameHeader: Equatable, Sendable {
    public var key: String
    public var value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

/// 飞书长连接二进制帧（pbbp2.Frame）
public struct FeishuFrame: Equatable, Sendable {
    /// 控制帧类型（心跳 ping/pong 等）
    public static let methodControl: Int32 = 0
    /// 数据帧类型（事件推送与回执）
    public static let methodData: Int32 = 1

    /// 帧头 key：消息类型（ping / pong / event / card）
    public static let headerType = "type"
    /// 帧头 key：分片消息唯一 ID
    public static let headerMessageId = "message_id"
    /// 帧头 key：分片总数
    public static let headerSum = "sum"
    /// 帧头 key：当前分片序号（从 0 开始）
    public static let headerSeq = "seq"
    /// 帧头 key：业务处理耗时（毫秒，ACK 时回传）
    public static let headerBizRT = "biz_rt"

    /// 消息类型：心跳请求
    public static let typePing = "ping"
    /// 消息类型：心跳响应
    public static let typePong = "pong"
    /// 消息类型：事件推送
    public static let typeEvent = "event"
    /// 消息类型：交互卡片回调
    public static let typeCard = "card"

    public var seqId: UInt64
    public var logId: UInt64
    public var service: Int32
    public var method: Int32
    public var headers: [FeishuFrameHeader]
    public var payloadEncoding: String
    public var payloadType: String
    public var payload: Data
    public var logIdNew: String

    public init(
        seqId: UInt64 = 0,
        logId: UInt64 = 0,
        service: Int32 = 0,
        method: Int32 = 0,
        headers: [FeishuFrameHeader] = [],
        payloadEncoding: String = "",
        payloadType: String = "",
        payload: Data = Data(),
        logIdNew: String = ""
    ) {
        self.seqId = seqId
        self.logId = logId
        self.service = service
        self.method = method
        self.headers = headers
        self.payloadEncoding = payloadEncoding
        self.payloadType = payloadType
        self.payload = payload
        self.logIdNew = logIdNew
    }

    public func headerValue(for key: String) -> String? {
        headers.first { $0.key == key }?.value
    }

    /// 编码为 Protobuf 二进制数据
    public func encode() -> Data {
        var out = Data()
        if seqId != 0 { ProtoWire.writeVarintField(1, value: seqId, to: &out) }
        if logId != 0 { ProtoWire.writeVarintField(2, value: logId, to: &out) }
        if service != 0 { ProtoWire.writeVarintField(3, value: UInt64(bitPattern: Int64(service)), to: &out) }
        if method != 0 { ProtoWire.writeVarintField(4, value: UInt64(bitPattern: Int64(method)), to: &out) }
        for header in headers {
            var hData = Data()
            if !header.key.isEmpty { ProtoWire.writeStringField(1, value: header.key, to: &hData) }
            if !header.value.isEmpty { ProtoWire.writeStringField(2, value: header.value, to: &hData) }
            ProtoWire.writeBytesField(5, value: hData, to: &out)
        }
        if !payloadEncoding.isEmpty { ProtoWire.writeStringField(6, value: payloadEncoding, to: &out) }
        if !payloadType.isEmpty { ProtoWire.writeStringField(7, value: payloadType, to: &out) }
        if !payload.isEmpty { ProtoWire.writeBytesField(8, value: payload, to: &out) }
        if !logIdNew.isEmpty { ProtoWire.writeStringField(9, value: logIdNew, to: &out) }
        return out
    }

    /// 从 Protobuf 二进制数据解码
    public static func decode(from data: Data) throws -> FeishuFrame {
        var reader = ProtoReader(data: data)
        var frame = FeishuFrame()
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)
            switch (fieldNumber, wireType) {
            case (1, ProtoWire.varint):
                frame.seqId = try reader.readVarint()
            case (2, ProtoWire.varint):
                frame.logId = try reader.readVarint()
            case (3, ProtoWire.varint):
                frame.service = Int32(truncatingIfNeeded: try reader.readVarint())
            case (4, ProtoWire.varint):
                frame.method = Int32(truncatingIfNeeded: try reader.readVarint())
            case (5, ProtoWire.lengthDelimited):
                let bytes = try reader.readLengthDelimited()
                frame.headers.append(try decodeHeader(from: bytes))
            case (6, ProtoWire.lengthDelimited):
                frame.payloadEncoding = try reader.readString()
            case (7, ProtoWire.lengthDelimited):
                frame.payloadType = try reader.readString()
            case (8, ProtoWire.lengthDelimited):
                frame.payload = try reader.readLengthDelimited()
            case (9, ProtoWire.lengthDelimited):
                frame.logIdNew = try reader.readString()
            default:
                try reader.skip(wireType: wireType)
            }
        }
        return frame
    }

    private static func decodeHeader(from data: Data) throws -> FeishuFrameHeader {
        var reader = ProtoReader(data: data)
        var key = ""
        var value = ""
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)
            switch (fieldNumber, wireType) {
            case (1, ProtoWire.lengthDelimited):
                key = try reader.readString()
            case (2, ProtoWire.lengthDelimited):
                value = try reader.readString()
            default:
                try reader.skip(wireType: wireType)
            }
        }
        return FeishuFrameHeader(key: key, value: value)
    }
}

/// 最小化 Protobuf wire 编解码器（零第三方依赖）
private enum ProtoWire {
    /// Varint 线类型
    static let varint = 0
    /// 64 位定长线类型
    static let fixed64 = 1
    /// 长度前缀线类型
    static let lengthDelimited = 2
    /// 32 位定长线类型
    static let fixed32 = 5

    static func writeVarint(_ value: UInt64, to data: inout Data) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v))
    }

    static func writeTag(fieldNumber: Int, wireType: Int, to data: inout Data) {
        writeVarint(UInt64((fieldNumber << 3) | wireType), to: &data)
    }

    static func writeVarintField(_ fieldNumber: Int, value: UInt64, to data: inout Data) {
        writeTag(fieldNumber: fieldNumber, wireType: varint, to: &data)
        writeVarint(value, to: &data)
    }

    static func writeBytesField(_ fieldNumber: Int, value: Data, to data: inout Data) {
        writeTag(fieldNumber: fieldNumber, wireType: lengthDelimited, to: &data)
        writeVarint(UInt64(value.count), to: &data)
        data.append(value)
    }

    static func writeStringField(_ fieldNumber: Int, value: String, to data: inout Data) {
        writeBytesField(fieldNumber, value: Data(value.utf8), to: &data)
    }
}

private enum ProtoDecodeError: Error {
    case truncated
    case malformedVarint
    case unsupportedWireType(Int)
}

private struct ProtoReader {
    let bytes: [UInt8]
    var offset: Int = 0

    init(data: Data) {
        self.bytes = Array(data)
    }

    var isAtEnd: Bool { offset >= bytes.count }

    mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return result
            }
            shift += 7
            if shift >= 64 {
                throw ProtoDecodeError.malformedVarint
            }
        }
        throw ProtoDecodeError.truncated
    }

    mutating func readLengthDelimited() throws -> Data {
        let length = Int(try readVarint())
        guard length >= 0, offset + length <= bytes.count else {
            throw ProtoDecodeError.truncated
        }
        let slice = Data(bytes[offset..<(offset + length)])
        offset += length
        return slice
    }

    mutating func readString() throws -> String {
        let data = try readLengthDelimited()
        return String(decoding: data, as: UTF8.self)
    }

    mutating func skip(wireType: Int) throws {
        switch wireType {
        case ProtoWire.varint:
            _ = try readVarint()
        case ProtoWire.fixed64:
            guard offset + 8 <= bytes.count else { throw ProtoDecodeError.truncated }
            offset += 8
        case ProtoWire.lengthDelimited:
            _ = try readLengthDelimited()
        case ProtoWire.fixed32:
            guard offset + 4 <= bytes.count else { throw ProtoDecodeError.truncated }
            offset += 4
        default:
            throw ProtoDecodeError.unsupportedWireType(wireType)
        }
    }
}
