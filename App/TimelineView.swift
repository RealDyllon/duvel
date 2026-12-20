import AppKit
import SwiftUI

struct PlaybackTimeline: View {
    @ObservedObject var player: Player
    @Binding var scrubbing: Bool

    @State private var previewPosition: Double?

    private var duration: Double {
        guard player.duration.isFinite, player.duration > 0 else { return 0 }
        return player.duration
    }

    private var displayedPosition: Double {
        previewPosition ?? min(max(player.position, 0), duration)
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(Self.timestamp(displayedPosition))
                .accessibilityIdentifier("duvel.elapsed")

            NativePlaybackSlider(
                player: player,
                scrubbing: $scrubbing,
                previewPosition: $previewPosition,
                duration: duration
            )
            .frame(maxWidth: .infinity)
            .frame(height: 26)

            Text(duration > 0 ? "-" + Self.timestamp(max(0, duration - displayedPosition)) : "--:--")
                .accessibilityIdentifier("duvel.remaining")
        }
        .font(.system(size: 11, weight: .regular, design: .monospaced))
        .foregroundStyle(.white.opacity(0.85))
        .frame(maxWidth: .infinity)
        .frame(height: 26)
        .accessibilityElement(children: .contain)
    }

    fileprivate static func timestamp(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds)) : 0
        let hours = total / 3600
        let minutes = total / 60 % 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

private struct NativePlaybackSlider: NSViewRepresentable {
    @ObservedObject var player: Player
    @Binding var scrubbing: Bool
    @Binding var previewPosition: Double?
    let duration: Double

    func makeCoordinator() -> Coordinator {
        Coordinator(player: player, scrubbing: $scrubbing, previewPosition: $previewPosition)
    }

    func makeNSView(context: Context) -> PlaybackSlider {
        let slider = PlaybackSlider(frame: NSRect(x: 0, y: 0, width: 400, height: 26))
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.sliderChanged(_:))
        slider.isContinuous = true
        slider.onScrubbingChanged = { [weak coordinator = context.coordinator] active in
            coordinator?.setScrubbing(active)
        }
        slider.setAccessibilityLabel("Playback position")
        slider.setAccessibilityHelp("Drag to choose a playback position, or use the arrow keys to adjust it.")
        slider.setAccessibilityIdentifier("duvel.timeline")
        return slider
    }

    func updateNSView(_ slider: PlaybackSlider, context: Context) {
        context.coordinator.player = player
        let enabled = player.hasMedia && player.seekable && duration > 0
        slider.isEnabled = enabled
        slider.alphaValue = enabled ? 1 : 0.45
        slider.minValue = 0
        slider.maxValue = enabled ? duration : 1
        if !context.coordinator.isScrubbing {
            slider.doubleValue = enabled ? min(max(player.position, 0), duration) : 0
        }
        slider.bufferedUntil = player.bufferedUntil
        slider.needsDisplay = true
    }

    @MainActor
    final class Coordinator: NSObject {
        var player: Player
        @Binding var scrubbing: Bool
        @Binding var previewPosition: Double?
        private(set) var isScrubbing = false

        init(player: Player, scrubbing: Binding<Bool>, previewPosition: Binding<Double?>) {
            self.player = player
            self._scrubbing = scrubbing
            self._previewPosition = previewPosition
        }

        func setScrubbing(_ active: Bool) {
            isScrubbing = active
            scrubbing = active
            if !active, let target = previewPosition {
                previewPosition = nil
                player.seek(to: target)
            }
        }

        @objc func sliderChanged(_ slider: NSSlider) {
            guard player.hasMedia, player.seekable, player.duration > 0 else { return }
            let position = min(max(slider.doubleValue, 0), player.duration)
            // AppKit may send its last continuous action before mouse-up.
            if isScrubbing { previewPosition = position }
            else { player.seek(to: position) }
        }
    }
}

private final class PlaybackSlider: NSSlider {
    var onScrubbingChanged: ((Bool) -> Void)?
    var bufferedUntil: Double? {
        didSet { needsDisplay = true }
    }

    private var hovering = false {
        didSet { timelineCell.hovering = hovering }
    }

    private var timelineCell: PlaybackSliderCell { cell as! PlaybackSliderCell }

    override class var cellClass: AnyClass? {
        get { PlaybackSliderCell.self }
        set {}
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        updateTrackingAreas()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func accessibilityValue() -> Any? { doubleValue }
    override func accessibilityValueDescription() -> String? {
        guard isEnabled else { return nil }
        return "\(PlaybackTimeline.timestamp(doubleValue)) elapsed, \(PlaybackTimeline.timestamp(maxValue - doubleValue)) remaining"
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        onScrubbingChanged?(true)
        timelineCell.tracking = true
        track(event)
    }

    override func mouseDragged(with event: NSEvent) {
        if timelineCell.tracking { track(event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard timelineCell.tracking else { return }
        track(event)
        timelineCell.tracking = false
        onScrubbingChanged?(false)
    }

    private func track(_ event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        let fraction = min(1, max(0, (x - bounds.minX) / max(bounds.width, 1)))
        doubleValue = minValue + fraction * (maxValue - minValue)
        sendAction(action, to: target)
        needsDisplay = true
    }
}

private final class PlaybackSliderCell: NSSliderCell {
    var hovering = false {
        didSet { controlView?.needsDisplay = true }
    }

    var tracking = false {
        didSet { controlView?.needsDisplay = true }
    }

    private var bufferedFraction: CGFloat {
        guard let slider = controlView as? PlaybackSlider,
              let bufferedUntil = slider.bufferedUntil,
              bufferedUntil.isFinite,
              slider.maxValue > slider.minValue else { return 0 }
        return CGFloat(min(max((bufferedUntil - slider.minValue) / (slider.maxValue - slider.minValue), 0), 1))
    }

    override func drawBar(inside bounds: NSRect, flipped: Bool) {
        let rect = NSRect(x: bounds.minX, y: bounds.midY - 1, width: bounds.width, height: 2)
        NSColor.white.withAlphaComponent(0.18).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()

        let buffered = bufferedFraction
        if buffered > 0 {
            let bufferRect = NSRect(x: rect.minX, y: rect.minY, width: rect.width * buffered, height: rect.height)
            NSColor.white.withAlphaComponent(0.35).setFill()
            NSBezierPath(roundedRect: bufferRect, xRadius: 1, yRadius: 1).fill()
        }

        let progress = maxValue > minValue ? CGFloat((doubleValue - minValue) / (maxValue - minValue)) : 0
        if progress > 0 {
            let progressRect = NSRect(x: rect.minX, y: rect.minY, width: rect.width * min(max(progress, 0), 1), height: rect.height)
            NSColor.white.withAlphaComponent(0.9).setFill()
            NSBezierPath(roundedRect: progressRect, xRadius: 1, yRadius: 1).fill()
        }
    }

    override func drawKnob(_ knobRect: NSRect) {
        NSColor.white.withAlphaComponent(0.95).setFill()
        let radius: CGFloat = hovering || tracking ? 5 : 4
        let bounds = controlView?.bounds ?? knobRect
        let progress = maxValue > minValue ? CGFloat((doubleValue - minValue) / (maxValue - minValue)) : 0
        let x = bounds.minX + bounds.width * min(max(progress, 0), 1)
        NSBezierPath(ovalIn: NSRect(x: x - radius, y: bounds.midY - radius,
                                    width: radius * 2, height: radius * 2)).fill()
    }
}
