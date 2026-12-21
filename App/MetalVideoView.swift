import AppKit
import Metal
import QuartzCore

final class DuvelMetalLayer: CAMetalLayer {
    private var previousColorspace: CGColorSpace?

    #if SMOKE
    private var handlersRemaining = 5
    #endif

    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            // AppKit can resize the view while MoltenVK is acquiring a drawable.
            // Only the render thread may change the swapchain's pixel size.
            guard !Thread.isMainThread else { return }
            guard newValue.width > 1, newValue.height > 1 else { return }
            super.drawableSize = newValue
        }
    }

    override var colorspace: CGColorSpace? {
        didSet {
            if colorspace != previousColorspace { flushColorChange() }
            previousColorspace = colorspace
        }
    }

    override var edrMetadata: CAEDRMetadata? {
        didSet {
            if edrMetadata != oldValue { flushColorChange() }
        }
    }

    override var wantsExtendedDynamicRangeContent: Bool {
        didSet {
            if wantsExtendedDynamicRangeContent != oldValue { flushColorChange() }
        }
    }

    private func flushColorChange() {
        // MoltenVK updates color state on mpv's render thread, which has no
        // Cocoa run loop to commit its implicit Core Animation transaction.
        if !Thread.isMainThread { CATransaction.flush() }
    }

    #if SMOKE
    override func nextDrawable() -> CAMetalDrawable? {
        guard let drawable = super.nextDrawable() else { return nil }
        if handlersRemaining > 0 {
            handlersRemaining -= 1
            drawable.addPresentedHandler { presented in
                print("duvel smoke: drawable presentedTime=\(presented.presentedTime)")
            }
        }
        return drawable
    }
    #endif
}

final class AppleVideoView: NSView {
    private let appleLayer: CALayer

    init(layer: CALayer) {
        self.appleLayer = layer
        super.init(frame: .zero)
        self.layer = layer
        wantsLayer = true
        updateLayerGeometry()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateLayerGeometry()
    }

    override func setBoundsSize(_ newSize: NSSize) {
        super.setBoundsSize(newSize)
        updateLayerGeometry()
    }

    override func layout() {
        super.layout()
        updateLayerGeometry()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLayerGeometry()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerGeometry()
    }

    private func updateLayerGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        appleLayer.frame = bounds
        appleLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        CATransaction.commit()
    }
}

final class MetalVideoView: NSView {
    private let metalLayer: CAMetalLayer
    var onUpdate: (() -> Void)?

    init(metalLayer: CAMetalLayer, onUpdate: @escaping () -> Void) {
        self.metalLayer = metalLayer
        self.onUpdate = onUpdate
        super.init(frame: .zero)
        layer = self.metalLayer
        wantsLayer = true
        self.metalLayer.pixelFormat = .rgba16Float
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateLayerGeometry()
    }

    override func setBoundsSize(_ newSize: NSSize) {
        super.setBoundsSize(newSize)
        updateLayerGeometry()
    }

    override func layout() {
        super.layout()
        updateLayerGeometry()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLayerGeometry()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerGeometry()
    }

    private func updateLayerGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = bounds
        metalLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        CATransaction.commit()
        onUpdate?()
    }

    override func viewDidHide() {
        super.viewDidHide()
        onUpdate?()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onUpdate?()
    }
}
