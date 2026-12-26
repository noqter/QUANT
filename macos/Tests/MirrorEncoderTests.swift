// Synthetic desktop, encoded and decoded locally. No windows or screen capture.
import CoreGraphics
import CoreText
import CoreVideo
import Foundation

@main
private struct MirrorEncoderTests {
    private enum Scene { case solid, text, cursor, scroll, desktop }

    private static func check(_ condition: Bool, _ why: String) throws {
        if !condition { throw QError(why) }
    }

    // A stream without B frames can still queue five frames in WebKit when
    // the SPS omits its reorder limit. Use an independent parser when present.
    private static func checkReorderLimit(_ packet: Data) throws {
        guard let ffmpeg = Q.executable("ffmpeg") else { return }
        func run(_ arguments: [String]) throws -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = ffmpeg
            process.arguments = ["-nostdin", "-hide_banner"] + arguments
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            try check(process.terminationStatus == 0, "FFmpeg could not inspect the mirror stream.")
            return String(decoding: output, as: UTF8.self)
        }
        guard try run(["-bsfs"]).split(whereSeparator: \.isWhitespace).contains("trace_headers") else { return }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".h264")
        try packet.write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let trace = try run(["-v", "info", "-f", "h264", "-i", file.path, "-c:v", "copy",
                             "-bsf:v", "trace_headers", "-frames:v", "1", "-f", "null", "-"])
        let explicitZero = trace.split(whereSeparator: \.isNewline).contains {
            $0.contains("max_num_reorder_frames") && $0.hasSuffix("= 0")
        }
        try check(explicitZero, "WebKit needs an explicit SPS max_num_reorder_frames of zero.")
        print("Verified SPS max_num_reorder_frames = 0 with FFmpeg.")
    }

    private static func buffer(_ w: Int, _ h: Int, format: OSType = kCVPixelFormatType_32BGRA) throws -> CVPixelBuffer {
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        var image: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, format, options, &image) == kCVReturnSuccess, let image else {
            throw QError("Could not allocate \(w)×\(h) test image.")
        }
        return image
    }

    private static let layout = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

    private static func document() throws -> CGImage {
        guard let context = CGContext(data: nil, width: 1800, height: 1900, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: layout) else {
            throw QError("Could not create synthetic document.")
        }
        context.setFillColor(gray: 0.1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1800, height: 1900))
        let font = CTFontCreateWithName("Menlo" as CFString, 17, nil)
        for row in 0..<76 {
            let text = (0..<7).map { "\(row * $0 + 1)  Frame \(row + $0) / Preview  " }.joined()
            let line = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.94, alpha: 1)
            ])
            context.textPosition = CGPoint(x: 10, y: 25 * row + 6)
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
            context.setFillColor(red: 0.1, green: 0.5, blue: 0.95, alpha: 1)
            context.fill(CGRect(x: 50 + row * 73 % 1400, y: row * 25, width: 235, height: 20))
        }
        guard let page = context.makeImage() else { throw QError("Could not render document.") }
        return page
    }

    // Textured image pane for the desktop test. Deterministic color and grain
    // provide spatial detail without loading real images or capturing a screen.
    private static func texture() throws -> CGImage {
        guard let context = CGContext(data: nil, width: 820, height: 480, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: layout),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { throw QError("No bitmap.") }
        var seed: UInt32 = 23
        for y in 0..<context.height {
            for x in 0..<context.width {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let noise = Int(seed >> 26)
                let p = y * context.bytesPerRow + x * 4
                pixels[p] = UInt8((x / 8 + y / 12) % 192 + noise)
                pixels[p+1] = UInt8((x / 2 + y / 4) % 192 + noise)
                pixels[p+2] = UInt8((x / 4 + y / 2) % 192 + noise)
                pixels[p+3] = 255
            }
        }
        guard let panel = context.makeImage() else { throw QError("No texture.") }
        return panel
    }

    private static func render(_ page: CGImage, _ scene: Scene, _ frame: Int, _ w: Int, _ h: Int,
                               panel: CGImage? = nil) throws -> CVPixelBuffer {
        let image = try buffer(w, h)
        try check(CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess, "Cannot write test frame.")
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(image), width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(image),
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: layout) else { throw QError("No bitmap context.") }
        if scene == .solid {
            context.setFillColor(gray: 0.32, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        } else {
            let offset = scene == .scroll || scene == .desktop ? frame : 0
            context.draw(page, in: CGRect(x: -(offset * 13 % 500), y: -(offset * 31 % 580),
                                         width: page.width, height: page.height))
            if scene == .desktop, let panel {
                context.draw(panel, in: CGRect(x: abs((frame * 9) % 880 - 440), y: 80 + frame % 90,
                                              width: panel.width, height: panel.height))
            }
            if scene == .cursor || scene == .scroll {
                context.setFillColor(red: 0.85, green: 0.3, blue: 0.1, alpha: 1)
                let size = scene == .scroll ? 250 : 24
                context.fill(CGRect(x: 5 * frame % (w - size), y: 7 * frame % (h - size), width: size, height: size))
            }
        }
        // A white origin cell followed by nine bits checks orientation and exact frame order.
        for cell in 0...9 {
            let white = cell == 0 || (frame & (1 << (cell - 1))) != 0
            context.setFillColor(gray: white ? 1 : 0, alpha: 1)
            context.fill(CGRect(x: 32 * cell, y: h - 32, width: 32, height: 32))
        }
        return image
    }

    private static func verify(_ decoded: CVPixelBuffer, _ source: CVPixelBuffer, _ frame: Int) throws -> Double {
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        try check(CVPixelBufferGetWidth(decoded) == w && CVPixelBufferGetHeight(decoded) == h,
                  "Wrong dimensions for \(w)×\(h) frame \(frame).")
        try check(CVPixelBufferLockBaseAddress(decoded, .readOnly) == kCVReturnSuccess, "Cannot read YUV.")
        defer { CVPixelBufferUnlockBaseAddress(decoded, .readOnly) }
        try check(CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess, "Cannot read BGRA.")
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(decoded, 0)?.assumingMemoryBound(to: UInt8.self),
              let bgra = CVPixelBufferGetBaseAddress(source)?.assumingMemoryBound(to: UInt8.self) else {
            throw QError("Missing video planes.")
        }
        let yPitch = CVPixelBufferGetBytesPerRowOfPlane(decoded, 0)
        let rgbPitch = CVPixelBufferGetBytesPerRow(source)
        var marker = 0
        for bit in 0...9 where luma[16 * yPitch + 32 * bit + 16] > 128 { marker |= 1 << bit }
        try check(marker == 2 * frame + 1, "Incorrect ID \(marker) for \(w)×\(h) frame \(frame).")
        var sum = 0, samples = 0
        for y in stride(from: 32, to: h, by: 11) {
            for x in stride(from: 0, to: w, by: 11) {
                let p = y * rgbPitch + 4 * x
                let rgb = 66 * Int(bgra[p+2]) + 129 * Int(bgra[p+1]) + 25 * Int(bgra[p])
                sum += abs(Int(luma[y * yPitch + x]) - (16 + rgb / 256))
                samples += 1
            }
        }
        return Double(sum) / Double(samples)
    }

    static func main() throws {
        let encoder = BridgeMirrorEncoder(), decoder = BridgeVideoDecoder()
        let page = try document(), panel = try texture()
        for (scene, w, h, count) in [(Scene.solid, 960, 540, 30), (.text, 1200, 750, 30),
                                     (.cursor, 1280, 720, 315), (.scroll, 1280, 720, 180),
                                     (.desktop, 1280, 720, 120), (.cursor, 720, 1280, 45), (.text, 640, 360, 12)] {
            if scene == .scroll || scene == .desktop { encoder.reset() }
            var sizes = [Int](), keys = [Int](), times = [Double]()
            var maxError = 0.0
            for index in 0..<count {
                try autoreleasepool {
                    let source = try render(page, scene, index, w, h, panel: panel)
                    let start = DispatchTime.now().uptimeNanoseconds
                    let packet = try encoder.encode(source, forceKey: false)
                    times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                    try check(index > 0 || packet.key, "Missing initial key frame.")
                    try check(packet.data.count <= 640_000, "Transport limit exceeded.")
                    sizes.append(packet.data.count)
                    if packet.key {
                        let data = packet.data
                        try check(data.count > 8 && data.starts(with: [0,0,0,1]) && data[4] & 31 == 7 &&
                                  data[5] == 66 && data[6] & 0x40 != 0 && data[7] <= 31, "Incompatible SPS.")
                        if scene == .desktop && index == 0 { try checkReorderLimit(data) }
                        keys.append(index)
                        decoder.reset()
                    }
                    let image = try decoder.decode(packet.data, keyFrame: packet.key)
                    maxError = max(maxError, try verify(image, source, index))
                }
            }
            let warm = times.dropFirst().sorted()
            let mbps = Double(sizes.reduce(0,+)) * 8 * 30 / Double(count) / 1e6
            let peak = (0...max(0,count - 30)).map { sizes[$0...].prefix(30).reduce(0,+) }.max()!
            print(String(format: "%@ %dx%d %d frames, keys %@, max %d B, %.3f Mbps, peak %.3f Mbit/1s, first %.2f ms, warm p50 %.2f ms, p95 %.2f ms, max luma MAE %.2f",
                         String(describing: scene), w, h, count, String(describing: keys), sizes.max()!, mbps,
                         Double(peak) * 8 / 1e6, times[0], warm[warm.count/2], warm[warm.count*95/100], maxError))
            try check(maxError < 20, "Excessive image distortion in \(scene).")
            try check(peak <= 750_000, "Exceeded 6 Mbps over one second.")
            try check(zip(keys, keys.dropFirst()).allSatisfy { $1 - $0 >= 150 }, "Frequent IDR frames in \(scene).")
        }

        // Simulate a queue dropping a packet, then joining the stream afresh.
        let source = try render(page, .text, 12, 640, 360)
        _ = try encoder.encode(source, forceKey: false)
        decoder.reset()
        let next = try render(page, .text, 13, 640, 360)
        let recovery = try encoder.encode(next, forceKey: true)
        try check(recovery.key, "Key frame request ignored.")
        _ = try verify(decoder.decode(recovery.data, keyFrame: true), next, 13)
        for invalid in [try buffer(1282, 720), try buffer(1280, 800), try buffer(959, 540),
                        try buffer(640, 360, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)] {
            do {
                _ = try encoder.encode(invalid, forceKey: false)
            } catch { continue }
            throw QError("Invalid buffer accepted.")
        }
        try check(try encoder.encode(source, forceKey: false).key, "Missing key frame after error.")
    }
}
