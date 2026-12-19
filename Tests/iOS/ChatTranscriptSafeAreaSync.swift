import UIKit

/// 模拟 UITabBarController 后台预热后再推入导航栈时的安全区异步传播：
/// 1) 预热期 safeAreaInsets 为零，overlay = 88 -> contentInset.bottom 设为 88
/// 2) 首次推入转场开始时，父视图先跑 layout 推入 overlay = 88，此时 collectionView.safeAreaInsets 尚未更新（仍为 0）
/// 3) 紧接着 UIKit 将安全区传播到 collectionView（bottom = 34），列表触发安全区变更回调与布局
/// 4) 转场结束后父视图再次 layout 传入 overlay = 88
@MainActor final class SafeAreaSimulatedCollectionView: UICollectionView, UICollectionViewDataSource {
    var simulatedSafeAreaInsets: UIEdgeInsets = .zero {
        didSet {
            guard simulatedSafeAreaInsets != oldValue else { return }
            safeAreaInsetsDidChange()
            adjustedContentInsetDidChange()
            onSafeAreaInsetsDidChange?()
        }
    }
    var onSafeAreaInsetsDidChange: (() -> Void)?

    override var safeAreaInsets: UIEdgeInsets { simulatedSafeAreaInsets }
    override var adjustedContentInset: UIEdgeInsets {
        UIEdgeInsets(
            top: contentInset.top + simulatedSafeAreaInsets.top,
            left: contentInset.left + simulatedSafeAreaInsets.left,
            bottom: contentInset.bottom + simulatedSafeAreaInsets.bottom,
            right: contentInset.right + simulatedSafeAreaInsets.right
        )
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { 120 }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueReusableCell(withReuseIdentifier: "row", for: indexPath)
    }
}

@main struct ChatTranscriptSafeAreaSyncTest {
    @MainActor static func main() {
        var failed = false

        // 场景 1：预热期 safeArea = 0，首次推入时 safeArea.bottom 异步传播为 34，随后 viewDidAppear 结束
        do {
            let layout = UICollectionViewFlowLayout()
            layout.minimumLineSpacing = 0
            let list = SafeAreaSimulatedCollectionView(frame: CGRect(x: 0, y: 0, width: 466, height: 678), collectionViewLayout: layout)
            list.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "row")
            list.dataSource = list

            let driver = ChatTranscriptScrollDriver { _ in nil }
            driver.itemSize = { _ in CGSize(width: 466, height: 50) }
            driver.attach(list)
            list.onSafeAreaInsetsDidChange = {
                driver.handleSafeAreaInsetsDidChange()
            }

            // 后台预热：safeArea = .zero，overlay = 88
            driver.updateBottomOverlayHeight(88)
            driver.handleLayoutSubviews()
            driver.handleDidAppear()

            // 首次推入：父视图先 layout（此时 collectionView.safeAreaInsets 仍为 0）
            driver.updateBottomOverlayHeight(88)
            // UIKit 随后将安全区传播给 collectionView
            list.simulatedSafeAreaInsets = UIEdgeInsets(top: 82, left: 0, bottom: 34, right: 0)
            driver.handleLayoutSubviews()

            let duringAdjBottom = list.adjustedContentInset.bottom
            let duringOffset = list.contentOffset.y

            // 转场结束，父视图再次 layout
            driver.handleDidAppear()
            driver.updateBottomOverlayHeight(88)

            let afterAdjBottom = list.adjustedContentInset.bottom
            let afterOffset = list.contentOffset.y
            let expectedBottomOffset = list.contentSize.height - list.bounds.height + 88

            print("case1 prewarm->push: duringAdjB=\(duringAdjBottom) afterAdjB=\(afterAdjBottom) duringOffset=\(duringOffset) afterOffset=\(afterOffset) expected=\(expectedBottomOffset)")
            if abs(duringAdjBottom - 88) > 0.5 || abs(afterAdjBottom - 88) > 0.5 || abs(afterOffset - duringOffset) > 0.5 || abs(duringOffset - expectedBottomOffset) > 0.5 {
                print("FAIL case1")
                failed = true
            }
        }

        // 场景 2：用户在聊天页翻看历史期间安全区变化（如旋转或系统条变化），底栏总 inset 保持稳定且不把用户拉回底部
        do {
            let layout = UICollectionViewFlowLayout()
            layout.minimumLineSpacing = 0
            let list = SafeAreaSimulatedCollectionView(frame: CGRect(x: 0, y: 0, width: 466, height: 678), collectionViewLayout: layout)
            list.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "row")
            list.dataSource = list

            let driver = ChatTranscriptScrollDriver { _ in nil }
            driver.itemSize = { _ in CGSize(width: 466, height: 50) }
            driver.attach(list)
            list.onSafeAreaInsetsDidChange = {
                driver.handleSafeAreaInsetsDidChange()
            }

            list.simulatedSafeAreaInsets = UIEdgeInsets(top: 82, left: 0, bottom: 34, right: 0)
            driver.updateBottomOverlayHeight(88)
            driver.handleLayoutSubviews()
            driver.handleDidAppear()

            // 用户上滑翻看历史
            driver.scrollViewWillBeginDragging(list)
            list.contentOffset.y = 400
            driver.scrollViewDidScroll(list)
            driver.scrollViewDidEndDragging(list, willDecelerate: false)

            // 安全区底部发生变化（如横屏 34 -> 21），overlay 高度同步不变仍为 88
            list.simulatedSafeAreaInsets = UIEdgeInsets(top: 50, left: 0, bottom: 21, right: 0)
            print("case2 readingHistory: contentInsetB=\(list.contentInset.bottom) adjB=\(list.adjustedContentInset.bottom) offset=\(list.contentOffset.y)")
            if abs(list.adjustedContentInset.bottom - 88) > 0.5 || abs(list.contentOffset.y - 400) > 0.5 {
                print("FAIL case2")
                failed = true
            }
        }

        // 场景 3：键盘弹出与收起期间（overlayHeight 88 -> 388 -> 88），贴底跟随与回落保持正常
        do {
            let layout = UICollectionViewFlowLayout()
            layout.minimumLineSpacing = 0
            let list = SafeAreaSimulatedCollectionView(frame: CGRect(x: 0, y: 0, width: 466, height: 678), collectionViewLayout: layout)
            list.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "row")
            list.dataSource = list

            let driver = ChatTranscriptScrollDriver { _ in nil }
            driver.itemSize = { _ in CGSize(width: 466, height: 50) }
            driver.attach(list)
            list.onSafeAreaInsetsDidChange = {
                driver.handleSafeAreaInsetsDidChange()
            }

            list.simulatedSafeAreaInsets = UIEdgeInsets(top: 82, left: 0, bottom: 34, right: 0)
            driver.updateBottomOverlayHeight(88)
            driver.handleLayoutSubviews()
            driver.handleDidAppear()
            let baseOffset = list.contentOffset.y

            driver.updateBottomOverlayHeight(388)
            let keyboardOffset = list.contentOffset.y
            driver.updateBottomOverlayHeight(88)
            let restoredOffset = list.contentOffset.y

            print("case3 keyboard: base=\(baseOffset) kb=\(keyboardOffset) restored=\(restoredOffset)")
            if abs(keyboardOffset - (baseOffset + 300)) > 0.5 || abs(restoredOffset - baseOffset) > 0.5 {
                print("FAIL case3")
                failed = true
            }
        }

        exit(failed ? 1 : 0)
    }
}
