import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 分享扩展入口：承载 SwiftUI 发送页
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let composer = ShareComposer(context: extensionContext) { [weak self] url, completion in
            guard let self else {
                completion()
                return
            }
            self.openHostApp(url, completion: completion)
        }
        let host = UIHostingController(rootView: ShareComposeView(composer: composer))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        Task { await composer.load() }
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

/// 分享发送页（同系统表单）：选 Bot、编辑附言、查看附件
struct ShareComposeView: View {
    @Bindable var composer: ShareComposer

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(L("发送给", "To"), selection: $composer.selectedId) {
                        ForEach(composer.conversations) { conversation in
                            ConversationLabel(conversation: conversation).tag(Optional(conversation.id))
                        }
                    }
                    .pickerStyle(.navigationLink)
                }
                Section {
                    TextField(L("添加消息", "Add a message"), text: $composer.text, axis: .vertical)
                }
                if !composer.attachments.isEmpty {
                    Section(L("附件", "Attachments")) {
                        ForEach(composer.attachments) { item in
                            Label(item.displayName, systemImage: InlineToken.fromAttachment(item).symbol)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .disabled(composer.isSending)
            .overlay {
                if composer.conversations.isEmpty {
                    ContentUnavailableView(
                        L("还没有 Bot", "No Bots Yet"),
                        systemImage: "person.crop.circle.badge.plus",
                        description: Text(L("先打开 \(L10n.appName) 连上服务器", "Open \(L10n.appName) and connect to a server first"))
                    )
                }
            }
            .navigationTitle(L10n.appName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("取消", "Cancel"), role: .cancel) { composer.cancel() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if composer.isSending {
                        ProgressView()
                    } else {
                        Button(L("发送", "Send"), role: .confirm) { Task { await composer.send() } }
                            .disabled(!composer.canSend)
                    }
                }
            }
            .alert(composer.errorMessage ?? "", isPresented: Binding(
                get: { composer.errorMessage != nil },
                set: { if !$0 { composer.errorMessage = nil } }
            )) {}
        }
    }
}

/// 会话行：App 渲染好的头像与名称
private struct ConversationLabel: View {
    let conversation: ConversationShortcut

    var body: some View {
        Label {
            Text(conversation.name)
        } icon: {
            if let data = conversation.avatar, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .frame(width: DS.Avatar.lg, height: DS.Avatar.lg)
            } else {
                Image(systemName: conversation.isGroup ? "person.2.circle.fill" : "person.crop.circle.fill")
            }
        }
    }
}
