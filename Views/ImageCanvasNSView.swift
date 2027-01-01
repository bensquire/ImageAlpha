import AppKit
import IOSurface
import QuartzCore

class ImageCanvasNSView: NSView {

    /// Opens dropped files. The flag is set when they were promised and
    /// received into a temporary folder, so they belong to no one and
    /// shouldn't be saved back to.
    var openDropped: (([URL], Bool) -> Void)?
    /// What a drag out of the canvas carries; nil when there's nothing to drag.
    var dragOutProvider: (() -> PromisedPNG?)?

    let imageLayer = CALayer()
    private var backgroundLayer = CALayer()
    private let topShadow = CAGradientLayer()
    private let leftShadow = CAGradientLayer()

    var mouseIsDown = false {
        didSet { refreshCursor() }
    }
    var scrollZoomAccumulator: CGFloat = 0
    private var dragBackground = false
    private var dragStart: CGPoint = .zero
    private var potentialDragStart: CGPoint?
    var isDraggingOut = false

    var checkerboardStyle: ImageAlpha.BackgroundStyle? {
        didSet {
            applyBackground()
        }
    }

    var backgroundRenderer: BackgroundRendering? {
        didSet {
            guard let renderer = backgroundRenderer else { return }
            let newLayer = renderer.makeLayer()
            newLayer.frame = bounds
            newLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            layer?.replaceSublayer(backgroundLayer, with: newLayer)
            backgroundLayer = newLayer
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyBackground()
    }

    private func applyBackground() {
        guard let style = checkerboardStyle else { return }
        let isDark = CheckerboardBackground.isDark(effectiveAppearance)
        backgroundRenderer = makeBackgroundRenderer(for: style, isDark: isDark)
    }

    var displayImage: NSImage? {
        didSet {
            syncImageScale()
            if zoomingToFill != 0 {
                zoomToFill(scale: zoomingToFill)
            }
            updateImageLayer()
        }
    }

    /// Shown over `displayImage` while there is one. A layer takes the surface
    /// as it is (CALayer.h, `contents`); an 8 MP CGImage held the main thread
    /// for 22 ms while Core Animation converted its colours.
    var preview: IOSurface? {
        didSet {
            updateImageLayer()
        }
    }

    var originalImage: NSImage? {
        didSet {
            syncImageScale()
            imageOffset = .zero
            zoomToFill()
            updateImageLayer()
        }
    }

    var showOriginal: Bool = false {
        didSet {
            updateImageLayer()
        }
    }

    /// The middle button is held: the original shows wherever the result
    /// would. The canvas's own, since the sidebar's Show Original also ends
    /// Compare, and letting go would turn it off.
    private var isPeeking = false {
        didSet {
            updateImageLayer()
        }
    }

    var splitPosition: CGFloat? {
        didSet {
            updateSplitLayers()
            refreshCursor()
        }
    }

    private var originalLayer: CALayer?
    private var splitDividerLayer: CALayer?
    private var isDraggingSplit = false

    /// Setting it zooms to that factor and stops following the window size.
    var zoom: CGFloat {
        get { currentZoom }
        set {
            zoomingToFill = 0
            applyZoom(newValue)
        }
    }

    private(set) var zoomingToFill: CGFloat = 0
    var imageOffset: CGPoint = .zero

    var smooth: Bool = true {
        didSet {
            updateFilters()
        }
    }

    var imageFade: CGFloat = 1.0 {
        didSet {
            imageLayer.opacity = Float(imageFade)
        }
    }

    // MARK: - Init

    override init(frame: NSRect) {
        super.init(frame: frame)
        setupLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayers()
    }

    private func setupLayers() {
        let hostLayer = CALayer()
        self.layer = hostLayer
        self.wantsLayer = true

        backgroundLayer.frame = bounds
        backgroundLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        backgroundLayer.backgroundColor = CGColor(gray: 0.5, alpha: 1)

        imageLayer.magnificationFilter = .linear
        imageLayer.minificationFilter = .linear
        imageLayer.contentsGravity = .resize

        hostLayer.addSublayer(backgroundLayer)
        hostLayer.addSublayer(imageLayer)

        addShadows()
        registerForDraggedTypes(
            [.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        setUpTrackingArea()
    }

    private func setUpTrackingArea() {
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeInActiveApp, .inVisibleRect, .cursorUpdate, .mouseMoved],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    private func addShadows() {
        guard let hostLayer = layer else { return }
        let shadowHeight: CGFloat = 10
        let shadowWidth: CGFloat = 12
        let hostBounds = hostLayer.bounds

        let stop0 = CGColor(gray: 0, alpha: 0)
        let stop1 = CGColor(gray: 0, alpha: 0.04)
        let stop2 = CGColor(gray: 0, alpha: 0.11)
        let stop3 = CGColor(gray: 0, alpha: 0.3)

        topShadow.colors = [stop0, stop1, stop2, stop3]
        topShadow.autoresizingMask = [.layerWidthSizable, .layerMinYMargin]
        topShadow.frame = CGRect(
            x: 0, y: hostBounds.height - shadowHeight, width: hostBounds.width, height: shadowHeight)

        leftShadow.colors = [stop3, stop2, stop1, stop0]
        leftShadow.startPoint = CGPoint(x: 0, y: 0)
        leftShadow.endPoint = CGPoint(x: 1, y: 0)
        leftShadow.autoresizingMask = [.layerHeightSizable, .layerMaxXMargin]
        leftShadow.frame = CGRect(x: 0, y: 0, width: shadowWidth, height: hostBounds.height)

        hostLayer.addSublayer(leftShadow)
        hostLayer.addSublayer(topShadow)
    }

    // MARK: - Frame

    /// setFrameSize(_:), not the frame setter: size changes can arrive
    /// through either. /documentation/appkit/nsview/framedidchangenotification
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if zoomingToFill != 0 {
            zoomToFill(scale: zoomingToFill)
        } else {
            limitImageOffset()
            repositionImageLayer()
        }
    }

    override var isOpaque: Bool { backgroundRenderer != nil }

    // MARK: - Zoom

    func zoomToFill(scale: CGFloat = 1.0) {
        zoomingToFill = scale
        // Always use originalImage size for consistency (same as repositionImageLayer)
        guard let img = originalImage ?? displayImage else { return }
        let size = img.size
        let frameSize = frame.size
        guard frameSize.width > 0, frameSize.height > 0 else { return }
        var z = min(frameSize.width / size.width, frameSize.height / size.height) * scale
        if z > 1.0 {
            z = min(4.0, floor(z))
        }
        applyZoom(z)
    }

    @objc func zoomIn(_ sender: Any?) {
        zoom *= 2
    }

    @objc func zoomOut(_ sender: Any?) {
        zoom /= 2
    }

    private func applyZoom(_ z: CGFloat) {
        let clamped = min(16.0, max(1.0 / 128.0, z))
        // The offset is in view points: scaled too, it keeps the same part of
        // the image in the middle of the view.
        imageOffset.x *= clamped / currentZoom
        imageOffset.y *= clamped / currentZoom
        currentZoom = clamped
        limitImageOffset()
        updateFilters()
        repositionImageLayer()
    }

    /// Both sides of the compare split alike, or they'd differ in sharpness
    /// for a reason that has nothing to do with the palette.
    private func updateFilters() {
        for side in [imageLayer, originalLayer] {
            side?.magnificationFilter = smooth && currentZoom != 1.0 ? .linear : .nearest
            side?.minificationFilter = smooth ? .linear : .nearest
        }
    }

    private(set) var currentZoom: CGFloat = 2.0

    // MARK: - Image offset

    func limitImageOffset() {
        guard let img = originalImage ?? displayImage else { return }
        let size = frame.size
        let imgSize = img.size

        let halfWidth = (size.width + imgSize.width * currentZoom) / 2
        let halfHeight = (size.height + imgSize.height * currentZoom) / 2

        let clampedX = max(-halfWidth + 15, min(halfWidth - 15, imageOffset.x))
        let clampedY = max(-halfHeight + 15, min(halfHeight - 15, imageOffset.y))
        imageOffset = CGPoint(x: clampedX, y: clampedY)
    }

    // MARK: - Layer updates

    private func updateImageLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        syncLayerContents()
        repositionImageLayer()
        CATransaction.commit()
    }

    /// Single owner of layer *contents*: the main layer shows the quantized
    /// (or original, when toggled) image, and the compare split's layer always
    /// mirrors the original — so a newly loaded image can't split against the
    /// previous one. Geometry is owned by repositionImageLayer/updateSplitLayers.
    private func syncLayerContents() {
        let showsOriginal = showOriginal || isPeeking
        if let preview, !showsOriginal {
            imageLayer.contents = preview
        } else if let img = showsOriginal ? originalImage : displayImage {
            var rect = NSRect(origin: .zero, size: img.size)
            imageLayer.contents = img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        } else {
            imageLayer.contents = nil
        }
        if originalLayer != nil, let original = originalImage {
            var rect = NSRect(origin: .zero, size: original.size)
            originalLayer?.contents = original.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }
    }

    private func updateSplitLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let pos = splitPosition {
            if originalLayer == nil {
                let oLayer = CALayer()
                oLayer.contentsGravity = .resize
                layer?.insertSublayer(oLayer, above: imageLayer)
                originalLayer = oLayer
                updateFilters()

                let divider = CALayer()
                divider.backgroundColor = CGColor(gray: 1, alpha: 0.8)
                layer?.insertSublayer(divider, above: oLayer)
                splitDividerLayer = divider

                // First activation: populate the just-created layer. After
                // this, syncLayerContents keeps it fresh on image changes, so
                // divider drags don't re-convert the image every mouse move.
                syncLayerContents()
            }

            originalLayer?.isHidden = false
            splitDividerLayer?.isHidden = false
            layOutSplit(at: pos, imageFrame: imageLayer.frame)
        } else {
            originalLayer?.isHidden = true
            splitDividerLayer?.isHidden = true
            originalLayer?.mask = nil
            imageLayer.mask = nil
        }
        CATransaction.commit()
    }

    /// The original shows left of the divider and the result right of it,
    /// both over the same frame.
    private func layOutSplit(at position: CGFloat, imageFrame: CGRect) {
        let dividerX = bounds.width * position
        originalLayer?.frame = imageFrame
        applySplitMasks(dividerX: dividerX, imageFrame: imageFrame)
        splitDividerLayer?.frame = CGRect(x: dividerX - 2, y: 0, width: 4, height: bounds.height)
    }

    private func applySplitMasks(dividerX: CGFloat, imageFrame: CGRect) {
        let leftClip = dividerX - imageFrame.origin.x

        let origMask = CALayer()
        origMask.backgroundColor = CGColor.black
        origMask.frame = CGRect(x: 0, y: 0, width: leftClip, height: imageFrame.height)
        originalLayer?.mask = origMask

        let imgMask = CALayer()
        imgMask.backgroundColor = CGColor.black
        imgMask.frame = CGRect(
            x: leftClip, y: 0, width: imageFrame.width - leftClip, height: imageFrame.height)
        imageLayer.mask = imgMask
    }

    private func repositionImageLayer() {
        // Always use originalImage size for positioning so toggling showOriginal
        // doesn't change zoom/position. Fall back to displayImage if no original.
        guard let image = originalImage ?? displayImage else { return }
        let imageSize = image.size
        let viewSize = bounds.size

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let imageFrame = CGRect(
            x: imageOffset.x + viewSize.width / 2 - imageSize.width * currentZoom / 2,
            y: imageOffset.y + viewSize.height / 2 - imageSize.height * currentZoom / 2,
            width: imageSize.width * currentZoom,
            height: imageSize.height * currentZoom
        )
        imageLayer.frame = imageFrame
        imageLayer.opacity = Float(imageFade)
        if let pos = splitPosition {
            layOutSplit(at: pos, imageFrame: imageFrame)
        }
        CATransaction.commit()
    }

    func pointIsInImage(_ point: NSPoint) -> Bool {
        guard let image = displayImage ?? originalImage else { return false }
        let imageSize = image.size
        let frameSize = frame.size
        let halfWidth = max(50, imageSize.width * currentZoom + 15) / 2
        let halfHeight = max(50, imageSize.height * currentZoom + 15) / 2
        let offset = imageOffset
        return point.x >= offset.x + frameSize.width / 2 - halfWidth
            && point.y >= offset.y + frameSize.height / 2 - halfHeight
            && point.x <= offset.x + frameSize.width / 2 + halfWidth
            && point.y <= offset.y + frameSize.height / 2 + halfHeight
    }
}

// MARK: - Mouse & Gesture Events

extension ImageCanvasNSView {

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        isDraggingOut = false

        if let bg = backgroundRenderer, bg.canMove {
            dragBackground = !pointIsInImage(point)
            if !event.modifierFlags.isDisjoint(with: [.shift, .option, .command]) {
                dragBackground = !dragBackground
            }
        } else {
            dragBackground = false
        }

        dragStart = CGPoint(x: point.x, y: point.y)

        if isOnDivider(point) {
            isDraggingSplit = true
            return
        }

        // A press on the image may become a drag out, once it moves 4 points.
        if !dragBackground && pointIsInImage(point) && dragOutProvider?() != nil {
            potentialDragStart = point
        } else {
            potentialDragStart = nil
        }

        if (event.clickCount & 3) == 2 {
            potentialDragStart = nil
            imageOffset = .zero
            if zoomingToFill != 0 {
                zoom = 1.0
            } else {
                zoomToFill()
            }
        } else {
            mouseIsDown = true
            mouseDragged(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isDraggingOut else { return }

        let point = convert(event.locationInWindow, from: nil)

        if isDraggingSplit {
            let newPos = max(0.05, min(0.95, point.x / bounds.width))
            splitPosition = newPos
            return
        }

        if let start = potentialDragStart {
            let dx = point.x - start.x
            let dy = point.y - start.y
            if dx * dx + dy * dy > 16 {
                potentialDragStart = nil
                beginImageDrag(from: event)
                return
            }
        }

        let dx = point.x - dragStart.x
        let dy = point.y - dragStart.y
        dragStart = CGPoint(x: point.x, y: point.y)

        if let bg = backgroundRenderer, dragBackground {
            bg.moveBy(NSSize(width: dx, height: dy))
            repositionImageLayer()
        } else {
            pan(dx: dx, dy: dy)
        }
    }

    private func pan(dx: CGFloat, dy: CGFloat) {
        if hasImage {
            imageOffset = CGPoint(x: imageOffset.x + dx, y: imageOffset.y + dy)
            limitImageOffset()
        }
        repositionImageLayer()
    }

    override func mouseUp(with event: NSEvent) {
        endMouseTracking()
    }

    /// The button is up, or a drag session took the mouse and has finished.
    func endMouseTracking() {
        mouseIsDown = false
        potentialDragStart = nil
        isDraggingOut = false
        isDraggingSplit = false
    }

    /// Scrolling pans the image, as it would a document. With Command or
    /// Option held it zooms instead, for mice that can't pinch.
    override func scrollWheel(with event: NSEvent) {
        if !event.modifierFlags.isDisjoint(with: [.command, .option]) {
            zoom(byScrolling: event)
            return
        }
        // A mouse wheel reports lines, to be multiplied "by the line or row
        // height" (/documentation/appkit/nsevent/scrollingdeltay); 10 points
        // a line is our choice. Positive deltas scroll toward the top left,
        // which moves the image right and down.
        let pointsPerDelta: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
        pan(dx: event.scrollingDeltaX * pointsPerDelta, dy: -event.scrollingDeltaY * pointsPerDelta)
    }

    private func zoom(byScrolling event: NSEvent) {
        // Trackpads emit many small precise deltas per gesture; accumulate to
        // a threshold instead of doubling the zoom on every event.
        let delta = event.scrollingDeltaY
        if delta == 0 { return }
        if (delta > 0) != (scrollZoomAccumulator > 0) {
            scrollZoomAccumulator = 0
        }
        scrollZoomAccumulator += delta

        let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 40 : 3
        if scrollZoomAccumulator >= threshold {
            scrollZoomAccumulator = 0
            zoomIn(nil)
        } else if scrollZoomAccumulator <= -threshold {
            scrollZoomAccumulator = 0
            zoomOut(nil)
        }
    }

    override func magnify(with event: NSEvent) {
        let oldZoom = currentZoom
        var z: CGFloat
        if oldZoom + event.magnification > 1 {
            z = ((oldZoom / 20) + event.magnification / 4) * 20
        } else {
            // In proportion, so a pinch does as much at a large image's 0.1× as at 1×.
            z = oldZoom * (1 + event.magnification)
        }
        if (z > 1.0 && oldZoom < 1.0) || (z < 1.0 && oldZoom > 1.0) {
            z = 1.0
        }
        zoom = z
    }

    // No three-finger "show original": it fought three-finger drag and swipes.
    override func otherMouseDown(with event: NSEvent) {
        isPeeking = true
    }

    override func otherMouseUp(with event: NSEvent) {
        isPeeking = false
    }

}
