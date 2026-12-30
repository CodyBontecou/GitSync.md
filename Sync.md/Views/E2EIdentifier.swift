import SwiftUI

extension View {
    /// Sets `identifier` as the accessibility identifier, like
    /// `.accessibilityIdentifier(_:)`, and in DEBUG builds also places a hidden
    /// UIKit view with the same identifier behind the control.
    ///
    /// Argent's e2e runner on the iOS simulator resolves `tap: { id: … }` and
    /// `scroll-to` against the app's UIView hierarchy. SwiftUI controls are not
    /// UIViews, so without this anchor a test can only tap them at fixed screen
    /// points, which break whenever the layout or scroll position shifts. The
    /// anchor gives the runner a view with the control's id and its live frame;
    /// the tap itself still lands on the SwiftUI control, because the anchor
    /// takes no touches.
    ///
    /// The anchor is hidden from VoiceOver and the accessibility tree (so
    /// `describe` still lists the control once), and release builds get only
    /// the plain accessibility identifier.
    func e2eIdentifier(_ identifier: String) -> some View {
        #if DEBUG
        accessibilityIdentifier(identifier).e2eAnchor(identifier)
        #else
        accessibilityIdentifier(identifier)
        #endif
    }

    /// Only the hidden DEBUG anchor, for a control whose accessibility
    /// identifier is shared, such as the rows of a list. Does nothing in
    /// release builds.
    @ViewBuilder
    func e2eAnchor(_ identifier: String) -> some View {
        #if DEBUG
        background(E2EAnchorView(identifier: identifier).allowsHitTesting(false))
        #else
        self
        #endif
    }
}

#if DEBUG
private struct E2EAnchorView: UIViewRepresentable {
    let identifier: String

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.accessibilityIdentifier = identifier
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        view.accessibilityIdentifier = identifier
    }
}
#endif
