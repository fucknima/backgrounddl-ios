import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private let group = "group.com.example.backgrounddl.shared"
    private let key = "pendingSharedWebLinks"
    private let supportedTypes = [
        UTType.url.identifier,
        UTType.plainText.identifier,
        UTType.text.identifier,
        "com.apple.webarchive"
    ]

    private let titleText = UILabel()
    private let subtitle = UILabel()
    private let done = UIButton(type: .system)

    private var fallbackText = ""
    private var pendingAttempts = 0
    private var settled = false
    private var timeoutWorkItem: DispatchWorkItem?
    private var deliveredURL: URL?
    private var finishing = false
    private var completed = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        preferredContentSize = CGSize(width: 360, height: 320)

        let icon = UIImageView(image: UIImage(systemName: "arrow.down.circle.fill"))
        icon.tintColor = .systemBlue
        icon.contentMode = .scaleAspectFit
        icon.heightAnchor.constraint(equalToConstant: 46).isActive = true

        titleText.font = .preferredFont(forTextStyle: .headline)
        titleText.text = "发送到后台下载"
        titleText.textAlignment = .center
        subtitle.font = .preferredFont(forTextStyle: .subheadline)
        subtitle.numberOfLines = 0
        subtitle.textColor = .secondaryLabel
        subtitle.textAlignment = .center
        subtitle.text = "正在读取链接…"

        done.setTitle("完成并打开 App", for: .normal)
        done.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        done.setTitleColor(.white, for: .normal)
        done.backgroundColor = .systemBlue
        done.layer.cornerRadius = 12
        done.heightAnchor.constraint(equalToConstant: 46).isActive = true
        done.alpha = 0.45
        done.isEnabled = false
        done.addTarget(self, action: #selector(finish), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [icon, titleText, subtitle, done])
        stack.axis = .vertical
        stack.spacing = 14
        stack.setCustomSpacing(6, after: titleText)
        stack.setCustomSpacing(20, after: subtitle)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let card = UIView()
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 24
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        view.addSubview(card)
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor, constant: 4),
            card.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor, constant: -4),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -22),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -22)
        ])
        importLink()
    }

    deinit {
        timeoutWorkItem?.cancel()
    }

    private func importLink() {
        let items = (extensionContext?.inputItems ?? []).compactMap { $0 as? NSExtensionItem }
        fallbackText = items.compactMap { item in
            [item.attributedTitle?.string, item.attributedContentText?.string]
                .compactMap { $0 }
                .joined(separator: "\n")
        }.joined(separator: "\n")

        let providers = items.flatMap { $0.attachments ?? [] }
        let readable = providers.filter { provider in
            supportedTypes.contains { provider.hasItemConformingToTypeIdentifier($0) }
        }

        guard !readable.isEmpty else {
            if let url = DroppedLinkCodec.extract(fallbackText) {
                deliver(url)
            } else {
                show("没有收到网页链接。", success: false)
            }
            return
        }

        pendingAttempts = readable.count
        for provider in readable { load(provider) }

        let timeout = DispatchWorkItem { [weak self] in self?.finishAttempts() }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: timeout)
    }

    private func load(_ provider: NSItemProvider) {
        guard let type = supportedTypes.first(where: {
            provider.hasItemConformingToTypeIdentifier($0)
        }) else {
            settleAttempt()
            return
        }
        provider.loadItem(forTypeIdentifier: type, options: nil) { [weak self] item, _ in
            let url = DroppedLinkCodec.decode(item: item)
            DispatchQueue.main.async {
                guard let self, !self.settled else { return }
                if let url {
                    self.deliver(url)
                } else {
                    self.settleAttempt()
                }
            }
        }
    }

    private func settleAttempt() {
        pendingAttempts -= 1
        if pendingAttempts <= 0 { finishAttempts() }
    }

    private func finishAttempts() {
        guard !settled else { return }
        timeoutWorkItem?.cancel()
        if let url = DroppedLinkCodec.extract(fallbackText) {
            deliver(url)
        } else {
            show("无法读取网址。\n可以先复制链接，再打开 App，会自动载入。", success: false)
        }
    }

    private func deliver(_ url: URL) {
        guard !settled else { return }
        settled = true
        deliveredURL = url
        timeoutWorkItem?.cancel()

        var stored = false
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil,
           let defaults = UserDefaults(suiteName: group) {
            var pending = defaults.stringArray(forKey: key) ?? []
            if !pending.contains(url.absoluteString) { pending.append(url.absoluteString) }
            defaults.set(Array(pending.suffix(25)), forKey: key)
            defaults.synchronize()
            stored = (defaults.stringArray(forKey: key) ?? []).contains(url.absoluteString)
        }
        if !stored {
            // App Group missing (common with re-signed builds): use the
            // pasteboard, which the app detects on its next activation.
            UIPasteboard.general.setItems([
                [UTType.url.identifier: url, UTType.plainText.identifier: url.absoluteString]
            ], options: [:])
        }

        show(stored
             ? "已发送到「后台下载」\n点下方按钮打开 App"
             : "已复制链接到剪贴板\n点下方按钮打开 App",
             success: true)
    }

    private func show(_ message: String, success: Bool) {
        DispatchQueue.main.async {
            self.titleText.text = success ? "已添加到下载器" : "导入失败"
            self.subtitle.text = message
            self.done.setTitle(success ? "完成并打开 App" : "完成", for: .normal)
            self.done.isEnabled = true
            self.done.alpha = 1
        }
    }

    @objc private func finish() {
        guard !finishing else { return }
        finishing = true
        guard let url = deliveredURL else {
            complete()
            return
        }
        ShareLauncher.open(ShareLauncher.deepLink(for: url), from: self) { [weak self] _ in
            self?.complete()
        }
        // Never leave the share sheet waiting if the scene does not answer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.complete()
        }
    }

    private func complete() {
        guard !completed else { return }
        completed = true
        extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
    }
}

private enum ShareLauncher {
    static func deepLink(for link: URL) -> URL {
        var components = URLComponents()
        components.scheme = "backgrounddl"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "url", value: link.absoluteString)]
        return components.url ?? URL(string: "backgrounddl://open")!
    }

    /// Share extensions cannot call UIApplication.shared. Opening through the
    /// extension's UIScene is the remaining public path on current iOS.
    static func open(_ url: URL, from controller: UIViewController, completion: @escaping (Bool) -> Void) {
        var responder: UIResponder? = controller
        while let current = responder {
            if let scene = current as? UIScene {
                scene.open(url, options: nil) { success in
                    if success {
                        completion(true)
                    } else {
                        openViaExtensionContext(url, from: controller, completion: completion)
                    }
                }
                return
            }
            responder = current.next
        }
        openViaExtensionContext(url, from: controller, completion: completion)
    }

    private static func openViaExtensionContext(_ url: URL, from controller: UIViewController,
                                                completion: @escaping (Bool) -> Void) {
        guard let context = controller.extensionContext else {
            completion(false)
            return
        }
        context.open(url) { success in completion(success) }
    }
}
