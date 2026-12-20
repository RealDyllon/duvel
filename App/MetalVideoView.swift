import AppKit
import Metal
import QuartzCore

final class DuvelMetalLayer: CAMetalLayer {
    #if SMOKE
    private var handlersRemaining = 5
    #endif

    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            // AppKit proposes transient 0x0 and 1x1 sizes while attaching/resizing.
            guard newValue.width > 1, newValue.height > 1 else { return }
            super.drawableSize = newValue
        }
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

    override func layout() {
        super.layout()
        onUpdate?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onUpdate?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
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
