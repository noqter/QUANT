import AppKit
import Combine
import QuartzCore
import SwiftUI

/// Count distinct layer updates, using the intervals between them. The time
/// spent scanning a QR code or waiting for camera permission is never sampled.
struct BridgeFrameRate {
    private var samples = [CFTimeInterval]()

    mutating func record(at now: CFTimeInterval) {
        if let last = samples.last, now <= last || now - last >= 1.5 { samples.removeAll() }
        samples.append(now)
        while let first = samples.first, now - first > 1.5 || samples.count > 180 { samples.removeFirst() }
    }

    func value(at now: CFTimeInterval) -> Int? {
        guard let first = samples.first, let last = samples.last, now - last < 1.5,
              last - first >= 0.6 else { return nil }
        return Int((Double(samples.count - 1) / (last - first)).rounded())
    }
}

/// Keep frame changes local to the display layer. In particular, assigning a
/// CGImage must not invalidate the pairing UI or lay out the entire tool panel.
@MainActor
final class BridgeCameraFeed {
    @Published private(set) var preview: CGImage?
    let motion = BridgeMotionCheck()
    var jpegReason: BridgeJPEGReason?
    private(set) var incoming = 0
    private(set) var codec = ""
    private(set) var displayed = BridgeFrameRate()
    private var lastArrival: CFTimeInterval?

    func ingest(_ frame: CGImage, fps: Int, codec: String = "JPEG") {
        self.codec = codec
        let now = CACurrentMediaTime()
        if stalled(at: now) { displayed = BridgeFrameRate() }
        lastArrival = now
        incoming = fps
        preview = frame
    }

    func didDisplay() {
        let now = CACurrentMediaTime()
        displayed.record(at: now)
        motion.display(at: now)
    }

    func stalled(at now: CFTimeInterval) -> Bool {
        guard let lastArrival else { return false }
        return now - lastArrival >= 1.5
    }

    func clear() {
        motion.cancel()
        lastArrival = nil
        displayed = BridgeFrameRate()
        incoming = 0
        codec = ""
        jpegReason = nil
        preview = nil
    }
}

@MainActor
final class BridgePreviewView: NSView {
    private weak var feed: BridgeCameraFeed?
    private var subscription: AnyCancellable?
    private var pending: CGImage?
    private var changed = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Phone camera preview")
    }

    required init?(coder: NSCoder) { nil }

    func bind(_ camera: BridgeCameraFeed) {
        guard feed !== camera else { return }
        feed = camera
        subscription = camera.$preview.sink { [weak self] frame in
            self?.pending = frame
            self?.changed = true
            self?.needsDisplay = true
        }
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        guard changed else { return }
        changed = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = pending
        CATransaction.commit()
        if pending != nil { feed?.didDisplay() }
        pending = nil
    }
}

private struct BridgeCameraSurface: NSViewRepresentable {
    let feed: BridgeCameraFeed

    func makeNSView(context: Context) -> BridgePreviewView {
        let view = BridgePreviewView(frame: .zero)
        view.bind(feed)
        return view
    }

    func updateNSView(_ view: BridgePreviewView, context: Context) { view.bind(feed) }
}

struct BridgeCameraPanel: View {
    let feed: BridgeCameraFeed
    @ObservedObject private var motion: BridgeMotionCheck

    init(feed: BridgeCameraFeed) {
        self.feed = feed
        motion = feed.motion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                preview
                if let start = motion.started {
                    BridgeMotionTarget(start: start).frame(maxWidth: 250).frame(height: 255)
                }
            }
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                HStack(spacing: 12) {
                    if motion.started != nil {
                        Button("Cancel test") { motion.cancel() }
                    } else {
                        Button("10s motion test", systemImage: "scope") { motion.begin() }
                            .disabled(feed.preview == nil || feed.stalled(at: CACurrentMediaTime()))
                    }
                    if let result = motion.result {
                        Text(result).monospacedDigit().textSelection(.enabled)
                    } else {
                        Text("Measures this preview. No video is saved.").foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                if feed.codec == "JPEG", let reason = feed.jpegReason {
                    Label("Using JPEG. " + reason.message, systemImage: "info.circle")
                        .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .onDisappear { motion.cancel() }
    }

    private var preview: some View {
        BridgeCameraSurface(feed: feed)
            .frame(maxWidth: .infinity).frame(height: 255)
            .overlay {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    let now = CACurrentMediaTime()
                    if feed.preview == nil || feed.stalled(at: now) {
                        Text(feed.preview == nil
                             ? "Tap Start on your phone to use the camera."
                             : "Waiting for video. Keep the phone page open.")
                            .multilineTextAlignment(.center).padding()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.black, in: RoundedRectangle(cornerRadius: 8))
                    } else {
                        HStack(spacing: 8) {
                            Text(feed.codec).fontWeight(.semibold)
                            Divider().frame(height: 12)
                            if let rate = feed.displayed.value(at: now) {
                                Text("Preview \(rate) fps")
                            } else {
                                Text("Measuring preview…")
                            }
                            if feed.incoming > 0 {
                                Divider().frame(height: 12)
                                Text("Received \(feed.incoming) fps")
                            }
                        }
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .font(.caption.monospacedDigit()).padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    }
                }
                .foregroundStyle(.white).allowsHitTesting(false)
            }
    }
}
