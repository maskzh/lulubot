import LuluBotCore
import UIKit

/// 长按说话：键盘收起时长按输入框开始录音，事件交给 `ChatComposerTextView.onVoiceHold`。
/// 不要让输入框自身的手势等它失败：那样会与系统的长按类手势互相等待，静止按住时 `.began`
/// 被拖到抬手才触发，录音不足最短时长被丢弃。不加依赖时按住时长一到即识别，
/// 先于放大镜（0.5 秒）抢到触摸；轻点在时长前松手，长按判定失败，聚焦照常
extension ComposerUITextView {
    /// 键盘收起且可编辑时才启用长按说话
    func syncVoiceHoldAvailability() {
        voiceHoldRecognizer.isEnabled = !isFirstResponder && isEditable && coordinator?.parent.onVoiceHold != nil
    }

    @objc
    func handleVoiceHold(_ recognizer: UILongPressGestureRecognizer) {
        guard let onVoiceHold = coordinator?.parent.onVoiceHold else { return }
        switch recognizer.state {
        case .began:
            onVoiceHold(.began)
        case .changed:
            let localPoint = recognizer.location(in: self)
            let referenceView = window ?? superview ?? self
            let screenPoint = recognizer.location(in: referenceView)
            let zone = VoiceHold.zone(
                yFromInputTop: Double(localPoint.y),
                xInScreen: Double(screenPoint.x),
                screenWidth: Double(referenceView.bounds.width)
            )
            onVoiceHold(.moved(zone))
        case .ended, .cancelled, .failed:
            onVoiceHold(.ended)
        default:
            break
        }
    }
}
