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

        // In 24-bit passthrough quantizedImage is sourceImage itself, and it is
        // shown like any result; syncImageScale copying its own scale is a no-op.
        if !model.showOriginal,
            let qi = model.quantizedImage,
            nsView.displayImage !== qi
        {
            nsView.displayImage = qi
        }

        if nsView.preview !== model.preview {
            nsView.preview = model.preview
        }

        if nsView.originalImage !== model.sourceImage {
            nsView.originalImage = model.sourceImage
        }
    }
}
