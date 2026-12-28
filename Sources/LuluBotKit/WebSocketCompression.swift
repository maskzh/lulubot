import Foundation
import NIOHTTP1
#if canImport(zlib)
import zlib
#endif

/// RFC 7692 WebSocket `permessage-deflate` 无上下文继承（no_context_takeover）帧压缩与解压。
package enum WebSocketDeflate {
    /// 客户端在 WebSocket 升级请求中声明的压缩扩展头值（双端均采用无上下文继承，每条消息独立压/解压）
    package static let extensionHeaderValue = "permessage-deflate; client_no_context_takeover; server_no_context_takeover"
    /// 启用出站压缩的最小消息字节数（与 Go 服务端 `coder/websocket` 默认值 512 字节保持一致）
    package static let compressionThreshold = 512
    /// RFC 7692 同步刷新尾部标记（编码时去掉，解码时补回）
    private static let syncFlushTail: [UInt8] = [0x00, 0x00, 0xFF, 0xFF]
    /// 编解码单次输出缓冲区大小（64 KiB）
    private static let chunkSize = 64 * 1024
    /// zlib 原始 DEFLATE 内存级别（标准默认值）
    private static let deflateMemLevel: Int32 = 8

    package enum DecompressError: Error, Equatable {
        case unsupported
        case invalidStream
        case outputLimitExceeded
    }

    /// 当前平台是否具备原生 zlib 压缩能力
    package static var isSupported: Bool {
        #if canImport(zlib)
        true
        #else
        false
        #endif
    }

    /// 检查服务端 101 升级响应是否协商启用了无上下文继承的 `permessage-deflate`
    package static func isNegotiated(in headers: HTTPHeaders) -> Bool {
        guard isSupported else { return false }
        for entry in headers[canonicalForm: "Sec-WebSocket-Extensions"] {
            let tokens = entry
                .split(separator: ";")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            guard tokens.first == "permessage-deflate" else { continue }
            if tokens.contains("server_no_context_takeover") {
                return true
            }
        }
        return false
    }

    /// 压缩单条消息负载（去掉 RFC 7692 尾部 4 字节）；压缩后未变小或不支持时返回 nil
    package static func compress(_ input: Data) -> Data? {
        #if canImport(zlib)
        guard !input.isEmpty else { return nil }
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            deflateMemLevel,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { return nil }
        defer { deflateEnd(&stream) }

        var output = Data()
        output.reserveCapacity(min(input.count, chunkSize))
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        let ok: Bool = input.withUnsafeBytes { rawIn in
            guard let baseIn = rawIn.bindMemory(to: Bytef.self).baseAddress else { return false }
            stream.next_in = UnsafeMutablePointer(mutating: baseIn)
            stream.avail_in = uInt(input.count)

            while true {
                let status: Int32 = chunk.withUnsafeMutableBytes { rawOut in
                    guard let baseOut = rawOut.bindMemory(to: Bytef.self).baseAddress else { return Z_MEM_ERROR }
                    stream.next_out = baseOut
                    stream.avail_out = uInt(chunkSize)
                    return deflate(&stream, Z_SYNC_FLUSH)
                }
                guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                    return false
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    output.append(chunk, count: produced)
                }
                if stream.avail_in == 0 && stream.avail_out > 0 {
                    return true
                }
                if status == Z_BUF_ERROR && produced == 0 {
                    return false
                }
            }
        }

        guard ok, output.count >= syncFlushTail.count else { return nil }
        guard output.suffix(syncFlushTail.count).elementsEqual(syncFlushTail) else { return nil }
        output.removeLast(syncFlushTail.count)
        return output.count < input.count ? output : nil
        #else
        return nil
        #endif
    }

    /// 解压单条 RFC 7692 压缩消息（自动补回尾部 4 字节并限制最大解压字节数防炸弹）
    package static func decompress(_ input: Data, maxOutputBytes: Int) throws -> Data {
        #if canImport(zlib)
        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            -MAX_WBITS,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { throw DecompressError.invalidStream }
        defer { inflateEnd(&stream) }

        var source = Data(capacity: input.count + syncFlushTail.count)
        source.append(input)
        source.append(contentsOf: syncFlushTail)

        var output = Data()
        output.reserveCapacity(min(max(input.count * 2, 1024), maxOutputBytes))
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        try source.withUnsafeBytes { rawIn in
            guard let baseIn = rawIn.bindMemory(to: Bytef.self).baseAddress else {
                throw DecompressError.invalidStream
            }
            stream.next_in = UnsafeMutablePointer(mutating: baseIn)
            stream.avail_in = uInt(source.count)

            while true {
                let status: Int32 = chunk.withUnsafeMutableBytes { rawOut in
                    guard let baseOut = rawOut.bindMemory(to: Bytef.self).baseAddress else { return Z_MEM_ERROR }
                    stream.next_out = baseOut
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_SYNC_FLUSH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    if output.count + produced > maxOutputBytes {
                        throw DecompressError.outputLimitExceeded
                    }
                    output.append(chunk, count: produced)
                }
                if status == Z_STREAM_END {
                    break
                }
                if status == Z_OK {
                    if stream.avail_in == 0 && stream.avail_out > 0 {
                        break
                    }
                    continue
                }
                if status == Z_BUF_ERROR && stream.avail_in == 0 {
                    break
                }
                throw DecompressError.invalidStream
            }
        }
        return output
        #else
        throw DecompressError.unsupported
        #endif
    }
}
