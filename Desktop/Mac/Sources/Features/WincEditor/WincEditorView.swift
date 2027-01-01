import SwiftUI

/// SwiftUI bridge hosting `WincEditorNSView`.
struct WincEditorView: NSViewRepresentable {
    @ObservedObject var controller: WincEditorController

    func makeNSView(context: Context) -> WincEditorNSView {
        let view = WincEditorNSView(frame: .zero)
        view.controller = controller
        return view
    }

    func updateNSView(_ nsView: WincEditorNSView, context: Context) {
        if nsView.controller !== controller {
            nsView.controller = controller
        } else {
            nsView.renderNow()
        }
    }

    static func dismantleNSView(_ nsView: WincEditorNSView, coordinator: ()) {
        if nsView.controller?.attachedView === nsView {
            nsView.controller?.attachedView = nil
        }
        nsView.controller = nil
    }
}
