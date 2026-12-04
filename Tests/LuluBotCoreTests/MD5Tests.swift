import CryptoKit
import Foundation
import Testing
@testable import LuluBotCore

@Suite("MD5（不依赖 CryptoKit，供 Linux 使用）")
struct MD5Tests {
    private func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    @Test("RFC 1321 标准向量")
    func rfcVectors() {
        let vectors = [
            ("", "d41d8cd98f00b204e9800998ecf8427e"),
            ("a", "0cc175b9c0f1b6a831c399e269772661"),
            ("abc", "900150983cd24fb0d6963f7d28e17f72"),
            ("message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
            ("abcdefghijklmnopqrstuvwxyz", "c3fcd3d76192e4007dfb496cca67e13b"),
            ("12345678901234567890123456789012345678901234567890123456789012345678901234567890", "57edf4a22be3c955ac49da2e2107b67a")
        ]
        for (input, expected) in vectors {
            #expect(hex(MD5.hash(Data(input.utf8))) == expected, "\(input)")
        }
    }

    @Test("与 CryptoKit 结果一致（跨分组边界与多字节字符），已有会话 id 不变")
    func matchesCryptoKit() {
        for length in [55, 56, 63, 64, 65, 119, 120, 1000] {
            let data = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            #expect(MD5.hash(data) == Array(Insecure.MD5.hash(data: data)), "长度 \(length)")
        }
        let botScope = Data("bot-鹿鹿-1/schedule".utf8)
        #expect(MD5.hash(botScope) == Array(Insecure.MD5.hash(data: botScope)))
    }
}
