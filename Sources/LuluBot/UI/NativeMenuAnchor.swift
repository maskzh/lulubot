import AppKit
import LuluBotDesign
import SwiftUI

/// 记录 SwiftUI 视图对应的 NSView，供原生 `NSMenu` 在按钮处弹出（只做锚点，不参与命中测试）
@MainActor
final class NativeMenuAnchorBox {
    weak var view: NSView?
}

/// 原生菜单相对锚点视图的位置
enum NativeMenuPlacement {
    /// 锚点上方，左缘对齐（输入框「+」菜单）
    case aboveLeading
    /// 锚点下方，右缘对齐（顶栏「更多」菜单）
    case belowTrailing
    /// 锚点右侧，顶边对齐（侧栏「新建 Bot」菜单）
    case trailingTop
}

@MainActor
enum NativeMenuPresenter {
    /// 等按钮形态动画（如「+」旋转成「×」）先渲染一帧，再进入菜单跟踪（秒）
    static let animationLeadTime: TimeInterval = 0.05

    /// 在锚点处弹出原生菜单（同步，菜单关闭后返回）
    static func present(_ model: MenuModel, from anchor: NativeMenuAnchorBox, placement: NativeMenuPlacement) {
        guard let view = anchor.view, view.window != nil else { return }
        let menu = NativeMenuBuilder.nsMenu(model)
        guard !menu.items.isEmpty else { return }
        menu.update()
        let size = menu.size
        let spacing = DS.Popover.anchorSpacing
        // 锚点是非翻转坐标（y 向上），下面算的都是菜单外框左上角
        let point: NSPoint = switch placement {
        case .aboveLeading:
            // 菜单底边在锚点上缘之上
            NSPoint(x: view.bounds.minX, y: view.bounds.maxY + spacing + size.height)
        case .belowTrailing:
            // 菜单顶边在锚点下缘之下，右缘对齐
            NSPoint(x: view.bounds.maxX - size.width, y: view.bounds.minY - spacing)
        case .trailingTop:
            // 菜单顶边与锚点顶边对齐，放在右侧
            NSPoint(x: view.bounds.maxX + spacing, y: view.bounds.maxY)
        }
        menu.popUp(frameTopLeft: point, in: view)
    }
}

extension View {
    /// 记录本视图的 NSView，供 `NativeMenuPresenter.present` 定位菜单
    func nativeMenuAnchor(_ box: NativeMenuAnchorBox) -> some View {
        background(NativeMenuAnchorView(box: box))
    }
}

private struct NativeMenuAnchorView: NSViewRepresentable {
    let box: NativeMenuAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = PassthroughMenuAnchorView()
        box.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        box.view = view
    }
}

/// 只提供位置，不参与命中测试
private final class PassthroughMenuAnchorView: NSView {
    override func hitTest(_: NSPoint) -> NSView? { nil }
}
