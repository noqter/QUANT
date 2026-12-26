import CoreImage
import CoreVideo
import Foundation
import ImageIO

struct BridgeVideoPacket {
    let data: Data
    let fps: Int
    let session: UInt32
    let key: Bool
    let viewer: Bool
}

/// Serial, off-main worker for the camera pipe. Keep one decoded picture for
/// on-demand snapshots. Re-encode full resolution JPEG only for local viewers.
final class BridgeVideoReceiver {
    private let decoder = BridgeVideoDecoder()
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private var session: UInt32?
    private var latest: CVPixelBuffer?
    private var failed = false

    func reset() {
        decoder.reset()
        latest = nil
        session = nil
        failed = false
    }

    func receive(_ packet: BridgeVideoPacket, preview: (CGImage) -> Void, send: (String, String) -> Void) {
        if packet.session != session {
            reset()
            session = packet.session
        }
        guard !failed else { return }
        do {
            let buffer = try decoder.decode(packet.data, keyFrame: packet.key)
            latest = buffer
            let source = CIImage(cvPixelBuffer: buffer)
            let scale = min(1, 540 / max(source.extent.width, source.extent.height))
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let image = context.createCGImage(scaled, from: scaled.extent.integral,
                                                    format: .BGRA8, colorSpace: colorSpace) else {
                throw QError("Could not display the camera frame.")
            }
            preview(image)
            if packet.viewer { snapshot(packet.session, send: send) }
        } catch {
            failed = true
            latest = nil
            send("videoError", String(packet.session))
        }
    }

    func snapshot(_ requested: UInt32, send: (String, String) -> Void) {
        guard session == requested, let latest else { return }
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        if let jpeg = context.jpegRepresentation(of: CIImage(cvPixelBuffer: latest), colorSpace: colorSpace,
                                                 options: [quality: 0.81]) {
            send("obsFrame", "\(requested):" + jpeg.base64EncodedString())
        }
    }
}
