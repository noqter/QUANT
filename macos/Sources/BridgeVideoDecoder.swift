import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// One instance per camera stream. Feed all access units in order on the pipe
/// queue. Only the resulting images may be coalesced for the preview.
final class BridgeVideoDecoder {
    private var stream: Stream?

    func reset() { stream = nil }

    func decode(_ data: Data, keyFrame: Bool) throws -> CVPixelBuffer {
        do {
            guard (5...640_000).contains(data.count) else { throw Failure.malformed }
            return try data.withUnsafeBytes { bytes in
                let unit = try AccessUnit(bytes, keyFrame: keyFrame)
                if keyFrame, stream?.parameters != unit.parameters {
                    reset()
                    stream = try Stream(unit.parameters)
                }
                guard let stream else { throw Failure.missingKeyFrame }
                return try stream.decode(unit.block(in: bytes), keyFrame: keyFrame)
            }
        } catch {
            // A damaged reference frame makes later predictive frames unsafe to display.
            reset()
            throw error
        }
    }

    private enum Failure: Error {
        case malformed, missingKeyFrame, dimensions, dropped, videoToolbox(OSStatus)
    }

    private struct AccessUnit {
        private(set) var parameters: [Data] = []
        private var slices: [Range<Int>] = []

        init(_ bytes: UnsafeRawBufferPointer, keyFrame: Bool) throws {
            // Both three- and four-byte Annex B start codes are legal. Track
            // zero runs so that 00 00 03 in an escaped payload is never split.
            var start: Int?
            var zeros = 0
            for i in bytes.indices {
                let b = bytes[i]
                if b == 0 { zeros += 1; continue }
                if b == 1, zeros >= 2 {
                    if let start { try append(start..<(i - zeros), in: bytes, keyFrame: keyFrame) }
                    start = i + 1
                } else if start == nil {
                    throw Failure.malformed
                }
                zeros = 0
            }
            guard let start else { throw Failure.malformed }
            try append(start..<(bytes.count - zeros), in: bytes, keyFrame: keyFrame)
            guard !slices.isEmpty, parameters.count == (keyFrame ? 2 : 0) else {
                throw Failure.malformed
            }
        }

        private mutating func append(_ range: Range<Int>, in bytes: UnsafeRawBufferPointer,
                                     keyFrame: Bool) throws {
            guard range.count >= 2 else { throw Failure.malformed }
            let header = bytes[range.lowerBound]
            guard header & 0x80 == 0 else { throw Failure.malformed }
            let type = header & 0x1f
            switch type {
            case 7, 8:
                // The bridge uses a single baseline SPS/PPS pair, repeated on each IDR.
                guard keyFrame, slices.isEmpty, Int(type) == 7 + parameters.count,
                      (4...65_535).contains(range.count), header & 0x60 != 0,
                      type != 7 || bytes[range.lowerBound + 1] == 66 else { throw Failure.malformed }
                parameters.append(Data(bytes[range]))
            case 1, 5:
                // first_mb_in_slice == 0 is encoded as a single one bit. Allow
                // multiple slices but reject a second picture in the same packet.
                let first = bytes[range.lowerBound + 1] & 0x80 != 0
                guard range.count >= 3, first == slices.isEmpty, keyFrame == (type == 5),
                      !keyFrame || header & 0x60 != 0, slices.count < 80 * 80 else {
                    throw Failure.malformed
                }
                slices.append(range)
            case 6, 9, 12: break  // Supplemental information, delimiter or filler.
            default: throw Failure.malformed
            }
        }

        func block(in bytes: UnsafeRawBufferPointer) throws -> CMBlockBuffer {
            // VideoToolbox consumes AVCC lengths. Allocate one owned block so
            // neither a Data slice nor a borrowed pipe pointer outlives this call.
            let size = slices.reduce(0) { $0 + 4 + $1.count }
            let block = try CMBlockBuffer(length: size, flags: .assureMemoryNow)
            try block.withUnsafeMutableBytes { destination in
                guard destination.count == size else { throw Failure.malformed }
                var offset = 0
                for range in slices {
                    destination.storeBytes(of: UInt32(range.count).bigEndian, toByteOffset: offset, as: UInt32.self)
                    offset += 4
                    destination[offset..<(offset + range.count)].copyBytes(from: bytes[range])
                    offset += range.count
                }
            }
            return block
        }
    }

    private final class Stream {
        let parameters: [Data]
        private let format: CMVideoFormatDescription
        private let session: VTDecompressionSession

        init(_ parameters: [Data]) throws {
            self.parameters = parameters
            format = try CMVideoFormatDescription(h264ParameterSets: parameters, nalUnitHeaderLength: 4)
            let size = format.dimensions
            guard (1...1280).contains(size.width), (1...1280).contains(size.height) else {
                throw Failure.dimensions
            }
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ]
            var decoder: VTDecompressionSession?
            let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
                decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
                outputCallback: nil, decompressionSessionOut: &decoder)
            guard status == noErr, let decoder else { throw Failure.videoToolbox(status) }
            session = decoder
            VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_AllowBitstreamToChangeFrameDimensions,
                                 value: kCFBooleanFalse)
            // Optional on newer systems. Keep compatibility with the macOS 15 SDK.
            if #available(macOS 27.3, *) {
                VTSessionSetProperty(session, key: "EnableStrictBitstreamValidation" as CFString,
                                     value: kCFBooleanTrue)
            }
        }

        deinit { VTDecompressionSessionInvalidate(session) }

        // Without asynchronous or temporal processing VideoToolbox completes
        // the callback before returning. ARC retains the read-only pixel buffer.
        private final class Output: @unchecked Sendable {
            var image: CVPixelBuffer?
            var status: OSStatus = noErr
        }

        func decode(_ block: CMBlockBuffer, keyFrame: Bool) throws -> CVPixelBuffer {
            let sample = try CMSampleBuffer(dataBuffer: block, formatDescription: format, numSamples: 1,
                                            sampleTimings: [], sampleSizes: [block.dataLength])
            if !keyFrame { sample.sampleAttachments[0][.notSync] = true }
            let output = Output()
            let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [],
                                                           infoFlagsOut: nil) { code, flags, image, _, _ in
                output.status = code
                if !flags.contains(.frameDropped), !flags.contains(.frameInterrupted) {
                    output.image = image
                }
            }
            guard status == noErr else { throw Failure.videoToolbox(status) }
            guard output.status == noErr else { throw Failure.videoToolbox(output.status) }
            guard let image = output.image else { throw Failure.dropped }
            guard CVPixelBufferGetWidth(image) == format.dimensions.width,
                  CVPixelBufferGetHeight(image) == format.dimensions.height else { throw Failure.dimensions }
            return image
        }
    }
}
