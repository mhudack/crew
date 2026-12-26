import SwiftUI
import UIKit

/// Entry point for the Crew iOS Share Extension (`com.hudack.crew.share`).
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private var model: ShareSessionModel?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground

        let sessionModel = ShareSessionModel()
        self.model = sessionModel

        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        sessionModel.start(extensionItems: items)

        let rootView = ShareComposerView(
            model: sessionModel,
            onCancel: { [weak self] in self?.cancelShare() },
            onComplete: { [weak self] in self?.completeShare() }
        )

        let hosting = UIHostingController(rootView: rootView)
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        hosting.view.backgroundColor = .clear
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        hosting.didMove(toParent: self)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        model?.disconnectAll()
    }

    private func cancelShare() {
        model?.disconnectAll()
        let error = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        extensionContext?.cancelRequest(withError: error)
    }

    private func completeShare() {
        model?.disconnectAll()
        extensionContext?.completeRequest(returningItems: nil)
    }
}
