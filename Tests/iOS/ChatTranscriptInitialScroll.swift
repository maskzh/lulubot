import UIKit

@MainActor final class TextList: UICollectionView, UICollectionViewDataSource {
    var animatedOffsets: [CGFloat] = []
    override var contentOffset: CGPoint {
        didSet {
            if oldValue.y != contentOffset.y && UIView.areAnimationsEnabled && UIView.inheritedAnimationDuration > 0 {
                animatedOffsets.append(contentOffset.y)
            }
        }
    }
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { 60 }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        // 每行只有文字，行高固定以排除媒体和异步测量。
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "text", for: indexPath)
        var content = UIListContentConfiguration.cell()
        content.text = "普通文字消息 \(indexPath.item)"
        cell.contentConfiguration = content
        return cell
    }
}

@main struct ScrollTest {
    @MainActor static func main() {
        var failed = false
        for prewarm in [false, true] {
            // 用不同的预热和正式视口复现导航栏与底栏切换。
            let list = TextList(frame: CGRect(x: 0, y: 0, width: 390, height: 800), collectionViewLayout: UICollectionViewFlowLayout())
            list.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "text")
            list.dataSource = list
            // 使用应用实际的滚动驱动。
            let driver = ChatTranscriptScrollDriver { _ in nil }
            driver.itemSize = { _ in CGSize(width: 390, height: 50) }
            driver.attach(list)
            if prewarm {
                driver.isPrewarming = true
                driver.handleLayoutSubviews()
                driver.handleDidAppear()
                if driver.hasAppeared { failed = true }
                driver.isPrewarming = false
            }
            list.frame.size.height = 720
            UIView.animate(withDuration: 0.35) {
                driver.handleLayoutSubviews()
                driver.updateBottomOverlayHeight(88)
            }
            // 首帧已经贴底，出现回调不再修正。
            let first = list.contentOffset.y
            driver.handleDidAppear()
            print("prewarm=\(prewarm) first=\(first) appeared=\(list.contentOffset.y) animated=\(list.animatedOffsets)")
            if list.contentSize.height <= 720 || first != list.contentSize.height - 720 + 88 || first != list.contentOffset.y || !list.animatedOffsets.isEmpty { failed = true }
            // 正式显示后仍跟随键盘动画，返回会话保留阅读位置。
            list.animatedOffsets.removeAll()
            UIView.animate(withDuration: 0.25) { driver.updateBottomOverlayHeight(288) }
            if list.animatedOffsets.last != first + 200 { failed = true }
            driver.scrollViewWillBeginDragging(list)
            list.contentOffset.y = 300
            driver.scrollViewDidEndDragging(list, willDecelerate: false)
            driver.isPrewarming = false
            driver.handleLayoutSubviews()
            driver.handleDidAppear()
            if list.contentOffset.y != 300 { failed = true }
        }
        exit(failed ? 1 : 0)
    }
}
