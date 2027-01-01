import SwiftUI

struct ImageCanvasView: NSViewRepresentable {
    var model: DocumentModel
    var onDrop: (([URL], Bool) -> Void)?
    var dragOutProvider: (() -> PromisedPNG?)?

    func makeNSView(context: Context) -> ImageCanvasNSView {
        let view = ImageCanvasNSView(frame: .zero)
        view.openDropped = onDrop
        view.dragOutProvider = dragOutProvider
        view.zoomToFill()
        return view
    }

    func updateNSView(_ nsView: ImageCanvasNSView, context: Context) {
        if nsView.checkerboardStyle != model.selectedBackground {
            nsView.checkerboardStyle = model.selectedBackground
        }

        if nsView.showOriginal != model.showOriginal {
            nsView.showOriginal = model.showOriginal
        }

        // Compare keeps the divider where the user left it.
        let wantSplit: CGFloat? = model.compareMode ? (nsView.splitPosition ?? 0.5) : nil
        if nsView.splitPosition != wantSplit {
            nsView.splitPosition = wantSplit
        }

        if nsView.picture !== model.picture {
            nsView.picture = model.picture
        }

        if nsView.originalImage !== model.sourceImage {
            nsView.originalImage = model.sourceImage
        }
    }
}
