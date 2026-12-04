import LuluBotCore
import AppKit
import LuluBotDesign
import SwiftUI

/// Bot 独立窗口的窗口材质（「更多」菜单切换，按 Bot 记忆）
enum WindowMaterial: String, CaseIterable, Identifiable {
    /// 系统窗口底色（默认）
    case solid
    /// Liquid Glass 玻璃，透出并折射背后的桌面（清透 / 着色跟随系统「外观」设置）
    case glass
    /// 背后桌面模糊的磨砂底
    case frosted

    var id: String { rawValue }

    var title: String {
        switch self {
        case .solid: L("不透明", "Solid")
        case .glass: L("玻璃", "Glass")
        case .frosted: L("磨砂", "Frosted")
        }
    }
}

/// 窗口背景：不透明用系统窗口底色，玻璃与磨砂需窗口本身透明（见 makeStandaloneBotPanel）
struct WindowMaterialBackground: View {
    let material: WindowMaterial

    var body: some View {
        Group {
            switch material {
            case .solid: Rectangle().fill(.windowBackground)
            case .glass: GlassBackdrop()
            case .frosted: FrostedBackdrop()
            }
        }
        .ignoresSafeArea()
    }
}

private struct GlassBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSGlassEffectView {
        // 用标准样式，系统「外观 → Liquid Glass」的清透 / 着色设置会自动生效
        NSGlassEffectView()
    }

    func updateNSView(_ nsView: NSGlassEffectView, context: Context) {}
}

private struct FrostedBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        // 窗口失焦时也保持磨砂，不退回灰底
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// 窗口材质分段切换：系统分段控件，选中段用品牌色（SwiftUI 分段 Picker 在 macOS 上不跟随 tint）
struct WindowMaterialPicker: NSViewRepresentable {
    @Binding var selection: WindowMaterial

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: WindowMaterial.allCases.map(\.title),
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.changed(_:))
        )
        control.selectedSegmentBezelColor = NSColor(BrandTheme.accent)
        control.segmentDistribution = .fillEqually
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        control.selectedSegment = WindowMaterial.allCases.firstIndex(of: selection) ?? 0
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject {
        var parent: WindowMaterialPicker

        init(parent: WindowMaterialPicker) {
            self.parent = parent
        }

        @objc func changed(_ sender: NSSegmentedControl) {
            let all = WindowMaterial.allCases
            guard all.indices.contains(sender.selectedSegment) else { return }
            parent.selection = all[sender.selectedSegment]
        }
    }
}
