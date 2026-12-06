#if canImport(A2UICore)
import A2UICore
import BasicCatalog
#endif
import Foundation

/// 使用官方 A2UICore + BasicCatalog (v1.0) 及 Lulu Bot 扩展组件库对卡片组件树与数据模型做严格结构校验。
/// Linux 上无 A2UICore，只校验根组件
public enum A2UISurfaceValidator {
    /// 校验失败时返回的详细错误
    public struct ValidationFailure: Error, LocalizedError, Sendable {
        public let message: String

        public init(_ message: String) {
            self.message = message
        }

        public var errorDescription: String? { message }
    }

    /// 校验 A2UI v1.0 components 与可选 data 是否合法（包含 root 节点、组件类型、属性 schema、引用完整性与无循环）
    public static func validate(
        surfaceId: String,
        components: [[String: A2UIValue]],
        data: [String: A2UIValue]?
    ) async throws {
        guard !components.isEmpty else {
            throw ValidationFailure("components 不能为空，至少需要包含 id=\"root\" 的根组件。")
        }

        let envelopeData: Data
        do {
            envelopeData = try BotSurface.makeCreateSurfaceEnvelopeData(
                surfaceId: surfaceId,
                components: components,
                data: data
            )
        } catch {
            throw ValidationFailure("A2UI 载荷序列化失败：\(error.localizedDescription)")
        }

        #if canImport(A2UICore)
        let messages: [AgentToRendererMessage]
        do {
            messages = try AgentToRendererMessage.parseAll(from: envelopeData, protocolVersion: .v10)
        } catch {
            throw ValidationFailure("A2UI 协议信封校验失败：\(error.localizedDescription)")
        }

        let errors: [String] = await MainActor.run {
            let collector = ValidationErrorCollector()
            let processor = MessageProcessor(
                catalogs: [BasicCatalog.makeCatalog(version: .v10), LuluA2UIExtensions.schemaCatalog],
                actionHandler: collector,
                validationConfig: ValidationConfig(protocolVersion: .v10)
            )
            defer { processor.dispose() }
            processor.process(messages: messages)

            if !collector.messages.isEmpty {
                return collector.messages
            }
            guard let vm = processor.surfaceGroupModel[surfaceId], vm.rootNode != nil else {
                return ["未能解析出 id=\"root\" 的根组件，请确认 components 中存在 id 为 \"root\" 的有效组件。"]
            }
            return []
        }

        if !errors.isEmpty {
            let detail = errors.joined(separator: "；")
            throw ValidationFailure("A2UI 组件校验失败：\(detail)")
        }
        #else
        _ = envelopeData
        guard components.contains(where: { $0["id"] == .string("root") }) else {
            throw ValidationFailure("未能解析出 id=\"root\" 的根组件，请确认 components 中存在 id 为 \"root\" 的有效组件。")
        }
        #endif
    }
}

#if canImport(A2UICore)

private final class ValidationErrorCollector: ActionHandling, @unchecked Sendable {
    var messages: [String] = []

    func handle(action: ResolvedAction, from surfaceID: String) {}

    func handle(error: RendererError, from surfaceID: String) {
        messages.append(error.readableMessage)
    }
}

extension RendererError {
    /// 提取适合返回给 Agent 或界面展示的可读错误信息
    public var readableMessage: String {
        switch self {
        case .validationFailed(let detail):
            return detail.path.isEmpty ? detail.message : "[\(detail.path)] \(detail.message)"
        case .generic(let detail):
            return detail.code.isEmpty ? detail.message : "[\(detail.code)] \(detail.message)"
        }
    }
}
#endif
