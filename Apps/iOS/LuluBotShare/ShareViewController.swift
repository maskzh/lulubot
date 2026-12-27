import LuluBotCore
import LuluBotDesign
import UIKit

/// 分享扩展入口：读到内容后立即入队并通过深链拉起主 App，不再展示二级编辑页
final class ShareViewController: UIViewController {
    /// 是否已开始处理（视图可能多次出现，只处理一次）
    private var hasStarted = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DS.Surface.pageBackgroundUIColor
        // 读取大文件需要一点时间，先转圈表明正在处理，读完立即拉起主 App
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasStarted else { return }
        hasStarted = true
        Task { await receiveAndOpen() }
    }

    private func receiveAndOpen() async {
        if let error = await ShareQueue.enqueue(from: extensionContext) {
            presentFailure(error)
            return
        }
        if let url = PendingShareConfig.shareURL {
            await withCheckedContinuation { continuation in
                openHostApp(url) { continuation.resume() }
            }
        }
        extensionContext?.completeRequest(returningItems: nil)
    }

    /// 失败时提示一句话说明，确认后关闭扩展
    private func presentFailure(_ error: Error) {
        let alert = UIAlertController(title: L10n.appName, message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("好", "OK"), style: .default) { [weak self] _ in
            self?.extensionContext?.completeRequest(returningItems: nil)
        })
        present(alert, animated: true)
    }

    /// 沿响应链找到宿主 UIApplication 并打开自定义 URL Scheme 拉起主 App，等系统回调后再结束扩展避免过早退出
    private func openHostApp(_ url: URL, completion: @escaping @MainActor () -> Void) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:]) { _ in
                    Task { @MainActor in completion() }
                }
                return
            }
            responder = current.next
        }
        completion()
    }
}
