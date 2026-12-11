#if os(macOS)
import SwiftUI

/// 自己定尺寸的无边框浮窗（划词浮条、名称气泡）里 `NSHostingView` 的尺寸选项
public enum PanelHostingSizing {
    /// 只报告 intrinsic 尺寸供调用方测量（`fittingSize`），由调用方 `setFrame` 定窗口大小。
    /// 不开 `.minSize` / `.maxSize`：开着时宿主视图在 `windowDidLayout` 里按内容尺寸改窗口（`updateAnimatedWindowSize`），
    /// 再触发布局，形成「布局 → 改窗口 → 再布局」的重入，0.10.41 的栈溢出崩溃疑似由此引起（未能复现，属防御性修复）
    public static let options: NSHostingSizingOptions = [.intrinsicContentSize]
}
#endif
