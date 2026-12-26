// Offline integration test. FFmpeg encodes a generated calibration sequence.
// No camera, browser, network, display or existing video is used.
import CoreVideo
import Foundation

@main
private struct BridgeVideoDecoderTests {
    private static let keyInterval = 15
    private static let frames = 60

    private static func check(_ condition: Bool, _ why: String) throws {
        if !condition { throw QError(why) }
    }

    /// The four corners identify rotation and reflection. Six cells in the
    /// middle encode the frame number, including on predictive frames.
    private static func encode(_ width: Int, _ height: Int, count: Int) throws -> [Data] {
        guard let ffmpeg = Q.executable("ffmpeg") else { throw QError("Test requires local FFmpeg.") }
        var filters = [
            "testsrc2=size=\(width)x\(height):rate=30",
            "drawbox=x=0:y=0:w=64:h=64:c=white:t=fill",
            "drawbox=x=iw-64:y=0:w=64:h=64:c=black:t=fill",
            "drawbox=x=0:y=ih-64:w=64:h=64:c=red:t=fill",
            "drawbox=x=iw-64:y=ih-64:w=64:h=64:c=lime:t=fill",
            "drawbox=x=iw/2-96:y=ih/2-24:w=192:h=48:c=black:t=fill"
        ]
        for bit in 0..<6 {
            filters.append("drawbox=x=iw/2-96+\(32 * bit):y=ih/2-24:w=32:h=48:c=white:t=fill:enable='bitand(n,\(1 << bit))'")
        }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = ffmpeg
        process.standardOutput = pipe
        process.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i", filters.joined(separator: ","),
                             "-frames:v", String(count), "-an", "-pix_fmt", "yuv420p", "-c:v", "libx264",
                             "-profile:v", "baseline", "-level:v", "3.1", "-preset", "ultrafast", "-tune",
                             "zerolatency", "-g", String(keyInterval), "-sc_threshold", "0", "-threads", "2",
                             "-x264-params", "aud=1:repeat-headers=1:bframes=0:slices=4", "-f", "h264", "pipe:1"]
        try process.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try check(process.terminationStatus == 0, "Could not generate \(width)x\(height) AVC.")
        let delimiter = Data([0, 0, 0, 1, 9])
        var positions = [Int]()
        var offset = 0
        while let match = bytes.range(of: delimiter, in: offset..<bytes.endIndex) {
            positions.append(match.lowerBound)
            offset = match.upperBound
        }
        try check(positions.count == count && positions.first == 0, "Missing access unit delimiters.")
        positions.append(bytes.endIndex)
        // The delimiter is only needed to split FFmpeg's output. WebCodecs
        // can omit it. Test both representations and nonzero Data indices.
        return (0..<count).map { index in
            let unit = bytes[positions[index]..<positions[index + 1]]
            return index < frames / 2 ? unit : unit.dropFirst(6)
        }
    }

    private static func verify(_ image: CVPixelBuffer, _ w: Int, _ h: Int, _ index: Int) throws {
        try check(CVPixelBufferGetWidth(image) == w && CVPixelBufferGetHeight(image) == h,
                  "Wrong image dimensions at \(index).")
        try check(CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                  "Expected NV12 video range.")
        guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else {
            throw QError("Cannot lock image.")
        }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)?.assumingMemoryBound(to: UInt8.self)
        else { throw QError("Missing luma plane.") }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        func luma(_ x: Int, _ y: Int) -> Int { Int(base[y * stride + x]) }
        try check(luma(32,32) > 210 && luma(w-32,32) < 40 &&
                  (50...105).contains(luma(32,h-32)) && (120...190).contains(luma(w-32,h-32)),
                  "Corner markers shifted or mirrored at \(w)x\(h) frame \(index).")
        var decoded = 0
        for bit in 0..<6 where luma(w/2 - 80 + 32*bit,h/2) > 128 { decoded |= 1 << bit }
        try check(decoded == index, "Decoded \(decoded) instead of \(index) at \(w)x\(h).")
    }

    private static func invalidInputs(_ decoder: BridgeVideoDecoder, _ packets: [Data]) throws {
        let idr = packets[0], delta = packets[1]
        func reject(_ data: Data, _ key: Bool, _ name: String) throws {
            do {
                _ = try decoder.decode(data, keyFrame: key)
            } catch { return }
            throw QError("Accepted \(name).")
        }
        decoder.reset()
        try reject(delta, false, "delta without reference")
        try reject(Data(), true, "empty data")
        try reject(Data([0, 0, 0, 1, 0x65]), true, "header only")
        try reject(Data([0, 0, 1, 0x65, 0x88, 0xff]), true, "IDR without parameter sets")
        try reject(Data([0, 0, 0, 4, 0x65, 0x88, 0xff, 0x80]), true, "AVCC instead of Annex B")
        try reject(idr, false, "incorrect IDR flag")
        try reject(delta, true, "incorrect predictive flag")
        try reject(idr + idr, true, "two access units")
        try reject(idr + Data([0,0,1]), true, "dangling start code")
        try reject(try encode(1296, 240, count: 1)[0], true, "excessive width")
        try reject(try encode(240, 1296, count: 1)[0], true, "excessive height")

        try check(idr.count < 640_000, "Synthetic IDR exceeded the transport limit.")
        let boundary = idr + Data(repeating: 0, count: 640_000 - idr.count)
        try verify(decoder.decode(boundary, keyFrame: true), 960, 540, 0)
        try reject(boundary + Data([0]), true, "oversized access unit")
        try reject(delta, false, "predictive frame after packet loss")

        guard let idrStart = idr.range(of: Data([0,0,1,0x65]))?.lowerBound else {
            throw QError("Missing IDR in synthetic data.")
        }
        try reject(idr.prefix(upTo: idrStart), true, "parameter sets without image")
        try reject(idr.prefix(upTo: idrStart) + Data([0,0,1,0xe5,0xff,0xff]), true, "forbidden bit")
        try reject(idr.prefix(upTo: idrStart) + Data([0,0,1,0x65,0xff,0xff]), true, "corrupt slice")
        try verify(decoder.decode(idr, keyFrame: true), 960, 540, 0)
        try verify(decoder.decode(delta, keyFrame: false), 960, 540, 1)
        decoder.reset()
        try reject(delta, false, "reference retained across reset")
    }

    static func main() throws {
        let decoder = BridgeVideoDecoder()
        let first = try encode(960, 540, count: frames)
        var retained: CVPixelBuffer?
        for (w, h) in [(960,540), (1280,720), (540,960), (720,1280)] {
            let packets = w == 960 ? first : try encode(w, h, count: frames)
            var times = [Double]()
            for index in packets.indices {
                try autoreleasepool {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let image = try decoder.decode(packets[index], keyFrame: index % keyInterval == 0)
                    times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                    try verify(image, w, h, index)
                    if retained == nil { retained = image }
                }
            }
            let warm = times.dropFirst().sorted()
            print(String(format: "%dx%d %d frames, first %.3f ms, warm p50 %.3f ms, p95 %.3f ms",
                         w, h, packets.count, times[0], warm[warm.count/2], warm[warm.count*95/100]))
        }
        try invalidInputs(decoder, first)
        if let retained { try verify(retained, 960, 540, 0) }
        print("Verified orientation, frame order, format changes, retained pixels, invalid packets and reset.")
    }
}
