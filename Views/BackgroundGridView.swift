import SwiftUI

struct BackgroundGridView: View {
    var model: DocumentModel

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 4)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 4) {
            ForEach(BackgroundStyle.allBackgrounds) { style in
                let isSelected = model.selectedBackground == style
                // A button, not a tap gesture, so the keyboard and VoiceOver
                // reach it. WWDC24 "Catch up on accessibility in SwiftUI", 4:22
                Button {
                    model.selectedBackground = style
                } label: {
                    BackgroundThumbnailView(
                        style: style,
                        picture: model.quantizedPicture ?? model.sourceCGImage,
                        isSelected: isSelected
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(style.accessibilityName)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}

struct BackgroundThumbnailView: View {
    let style: BackgroundStyle
    let picture: AnyObject?
    let isSelected: Bool

    var body: some View {
        ZStack {
            backgroundView(for: style)
            PictureView(picture: picture)
                .padding(2)
        }
        .frame(minWidth: 30, minHeight: 30)
        .aspectRatio(1.3, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .overlay(
            RoundedRectangle(cornerRadius: 3)
                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
        )
    }

    @ViewBuilder
    private func backgroundView(for style: BackgroundStyle) -> some View {
        switch style {
        case .checkerboard:
            CheckerboardSwiftUIView()
        case .color(let r, let g, let b):
            Color(nsColor: NSColor(srgbRed: r, green: g, blue: b, alpha: 1))
        case .texture:
            if let nsImage = style.textureImage {
                Image(nsImage: nsImage)
                    .resizable()
            } else {
                Color.gray
            }
        }
    }
}

/// SwiftUI's Image takes no surface, and given an image of its own for each
/// result it has the colours converted on the main thread.
private struct PictureView: NSViewRepresentable {
    let picture: AnyObject?

    func makeNSView(context: Context) -> PictureNSView { PictureNSView() }

    func updateNSView(_ nsView: PictureNSView, context: Context) {
        if nsView.picture !== picture { nsView.picture = picture }
    }
}

private final class PictureNSView: NSView {
    var picture: AnyObject? { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsPlacement = .scaleProportionallyToFit
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.contents = picture
    }

    /// The button around it takes the clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct CheckerboardSwiftUIView: View {
    var body: some View {
        Canvas { context, size in
            let cellSize: CGFloat = 6
            let cols = Int(ceil(size.width / cellSize))
            let rows = Int(ceil(size.height / cellSize))
            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .color(Color(nsColor: CheckerboardBackground.checkerDark)))
            for row in 0..<rows {
                for col in 0..<cols where (row + col) % 2 == 0 {
                    let rect = CGRect(
                        x: CGFloat(col) * cellSize, y: CGFloat(row) * cellSize, width: cellSize,
                        height: cellSize)
                    context.fill(
                        Path(rect), with: .color(Color(nsColor: CheckerboardBackground.checkerLight)))
                }
            }
        }
    }
}
