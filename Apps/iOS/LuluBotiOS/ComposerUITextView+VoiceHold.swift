import LuluBotCore
import UIKit

/// 长按说话：键盘收起时长按输入框开始录音，事件交给 `ChatComposerTextView.onVoiceHold`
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
            onVoiceHold(.moved(isInside: bounds.contains(recognizer.location(in: self))))
        case .ended, .cancelled, .failed:
            onVoiceHold(.ended)
        default:
            break
        }
    }

    /// 键盘收起时，输入框自身的手势（点按聚焦、系统长按选字）都等长按说话判定失败后再处理：轻点照常弹键盘
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer === voiceHoldRecognizer && otherGestureRecognizer.view?.isDescendant(of: self) == true
    }
}
