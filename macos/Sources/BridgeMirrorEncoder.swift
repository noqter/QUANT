import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Owned by the serial screen capture queue. After skipping an encoded frame,
/// request a key frame before resuming the ordered stream.
final class BridgeMirrorEncoder {
    private var stream: Stream?

    func reset() { stream = nil }

    func encode(_ buffer: CVPixelBuffer, forceKey: Bool) throws -> (data: Data, key: Bool) {
        do {
            let width = CVPixelBufferGetWidth(buffer)
            let height = CVPixelBufferGetHeight(buffer)
            // Level 3.1 allows 3600 padded 16×16 macroblocks per picture at 30 fps.
            guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
                  (2...1280).contains(width), (2...1280).contains(height),
                  width.isMultiple(of: 2), height.isMultiple(of: 2),
                  ((width + 15) / 16) * ((height + 15) / 16) <= 3600 else { throw Failure.input }
            if stream?.width != width || stream?.height != height {
                reset()
                stream = try Stream(width, height)
            }
            guard let stream else { throw Failure.dropped }
            return try stream.encode(buffer, forceKey: forceKey)
        } catch {
            reset()
            throw error
        }
    }

    private enum Failure: Error {
        case input, malformed, dropped, bitrate, videoToolbox(OSStatus)
    }

    private final class Stream {
        let width: Int
        let height: Int
        private let session: VTCompressionSession
        private var frame: Int64 = 0
        private var recentSizes: [Int] = []

        init(_ width: Int, _ height: Int) throws {
            self.width = width
            self.height = height
            let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
            var encoder: VTCompressionSession?
            // WebKit can buffer several frames with the regular encoder, even
            // without B frames. Check the actual low-latency SPS before sending
            // and let the bridge use JPEG if constrained baseline is unavailable.
            let specification = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
            let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                codecType: kCMVideoCodecType_H264, encoderSpecification: specification,
                imageBufferAttributes: attributes, compressedDataAllocator: nil, outputCallback: nil,
                refcon: nil, compressionSessionOut: &encoder)
            guard status == noErr, let encoder else { throw Failure.videoToolbox(status) }
            session = encoder
            let settings: [CFString: Any] = [
                kVTCompressionPropertyKey_RealTime: true,
                kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel,
                kVTCompressionPropertyKey_AllowFrameReordering: false,
                kVTCompressionPropertyKey_ExpectedFrameRate: 30,
                kVTCompressionPropertyKey_AverageBitRate: 2_700_000,
                kVTCompressionPropertyKey_DataRateLimits: [675_000, 1], // bytes per second
                kVTCompressionPropertyKey_MaxKeyFrameInterval: 300
            ]
            let configured = VTSessionSetProperties(encoder, propertyDictionary: settings as CFDictionary)
            guard configured == noErr else { throw Failure.videoToolbox(configured) }
            let ready = VTCompressionSessionPrepareToEncodeFrames(encoder)
            guard ready == noErr else { throw Failure.videoToolbox(ready) }
        }

        deinit { VTCompressionSessionInvalidate(session) }

        // VideoToolbox can call the handler on its own thread. Each submission
        // owns its result, even if a session is invalidated after an error.
        private final class Output: @unchecked Sendable {
            private let lock = NSLock()
            private var result: Result<CMSampleBuffer, Failure> = .failure(.dropped)

            func receive(_ status: OSStatus, _ flags: VTEncodeInfoFlags, _ sample: CMSampleBuffer?) {
                lock.withLock {
                    if status != noErr {
                        result = .failure(.videoToolbox(status))
                    } else if let sample, !flags.contains(.frameDropped) {
                        result = .success(sample)
                    }
                }
            }

            func sample() throws -> CMSampleBuffer { try lock.withLock { try result.get() } }
        }

        func encode(_ buffer: CVPixelBuffer, forceKey: Bool) throws -> (data: Data, key: Bool) {
            let time = CMTime(value: frame, timescale: 30)
            let needsKey = forceKey || frame == 0
            let options = needsKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            let output = Output()
            let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer,
                presentationTimeStamp: time, duration: CMTime(value: 1, timescale: 30),
                frameProperties: options, infoFlagsOut: nil) { status, flags, sample in
                output.receive(status, flags, sample)
            }
            guard status == noErr else { throw Failure.videoToolbox(status) }
            let completed = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: time)
            guard completed == noErr else { throw Failure.videoToolbox(completed) }
            let sample = try output.sample()
            guard sample.presentationTimeStamp == time else { throw Failure.dropped }
            let packet = try annexB(sample)
            guard !needsKey || packet.key else { throw Failure.dropped }
            // Some encoders overshoot their data-rate limits on noisy input.
            // Let the bridge fall back before exceeding 6 Mbit per 30 frames.
            recentSizes.append(packet.data.count)
            if recentSizes.count > 30 { recentSizes.removeFirst() }
            guard recentSizes.reduce(0, +) <= 750_000 else { throw Failure.bitrate }
            frame += 1
            return packet
        }

        private func annexB(_ sample: CMSampleBuffer) throws -> (data: Data, key: Bool) {
            guard sample.numSamples == 1, let format = sample.formatDescription,
                  let lengthSize = format.nalUnitHeaderLength, [1, 2, 4].contains(lengthSize),
                  let block = sample.dataBuffer, (1...640_000).contains(block.dataLength) else {
                throw Failure.malformed
            }
            let key = (sample.sampleAttachments[0][.notSync] as? Bool) != true
            let start: [UInt8] = [0, 0, 0, 1]
            var data = Data()
            data.reserveCapacity(block.dataLength + 128)
            if key {
                let sets = format.parameterSets
                guard sets.count == 2, sets[0].count >= 4, sets[0][0] & 31 == 7,
                      sets[0][1] == 66, sets[0][2] & 0x40 != 0, sets[0][3] <= 31,
                      sets[1].count >= 4, sets[1][0] & 31 == 8 else { throw Failure.malformed }
                for parameter in sets {
                    data.append(contentsOf: start)
                    data.append(parameter)
                }
            }
            try block.withContiguousStorage { bytes in
                var offset = 0
                var hasPicture = false
                while offset < bytes.count {
                    guard bytes.count - offset >= lengthSize else { throw Failure.malformed }
                    var size = 0
                    for _ in 0..<lengthSize {
                        size = size << 8 | Int(bytes[offset])
                        offset += 1
                    }
                    guard size > 0, size <= bytes.count - offset else { throw Failure.malformed }
                    let type = bytes[offset] & 31
                    if type == 1 || type == 5 {
                        guard key == (type == 5) else { throw Failure.malformed }
                        hasPicture = true
                    }
                    data.append(contentsOf: start)
                    data.append(contentsOf: bytes[offset..<(offset + size)])
                    offset += size
                }
                guard hasPicture, data.count <= 640_000 else { throw Failure.malformed }
            }
            return (data, key)
        }
    }
}
