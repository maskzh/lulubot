import LuluBotCore
import Observation

/// 输入框编辑器代理：把 `@` 面板选中的候选胶囊交给当前编辑器在光标处精准替换（Mac 与 iOS 共用同一接口）
@MainActor
public final class MentionEditorProxy {
    /// 由编辑器注册的插入动作，返回是否已完成替换
    @ObservationIgnored public var insertHandler: ((InlineToken) -> Bool)?

    public init() {}

    /// 在编辑器当前光标处插入胶囊（IME 组字态先结束组字并连同组字区一并替换）
    public func insert(_ token: InlineToken) -> Bool {
        insertHandler?(token) ?? false
    }
}
