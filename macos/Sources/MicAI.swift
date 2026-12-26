import AVFoundation
import Darwin
import Foundation

/// The optional file processor implements QUANT's src/voice.rs /test protocol.
/// Constructing this value does not open a socket. Only processing a block does.
struct MicAI: Sendable {
    static let frames: AVAudioFrameCount = 6_144
    static let responseLimit = 262_144
    typealias Exchange = @Sendable (UInt16, Data) throws -> Data
    private let port: UInt16
    private let exchange: Exchange

    static func parsePort(_ text: String) -> UInt16? {
        guard (1...5).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = UInt16(text), value > 0 else { return nil }
        return value
    }

    init(port: String, exchange: @escaping Exchange = { try MicLoopback.post(port: $0, request: $1) }) throws {
        guard let value = Self.parsePort(port) else { throw QError("Enter a port from 1 to 65535.") }
        self.port = value
        self.exchange = exchange
    }

    private struct Request: Encodable {
        let timestamp: UInt64
        let buffer: Data
    }

    private struct Reply: Decodable {
        let changedVoiceBase64: String
    }

    /// Keep a full-size, zero-padded final request. Remove its padding from the reply.
    func process(_ source: AVAudioPCMBuffer, into output: AVAudioPCMBuffer, sequence: UInt64) throws {
        try Task.checkCancellation()
        guard source.format.sampleRate == 48_000, (1...2).contains(source.format.channelCount),
              !source.format.isInterleaved, source.frameLength > 0, source.frameLength <= Self.frames,
              output.format.channelCount == 1, output.format.sampleRate == 48_000,
              output.frameCapacity >= Self.frames * 2, let samples = source.floatChannelData,
              let mono = output.floatChannelData?[0] else { throw QError("Invalid voice conversion format.") }
        var pcm = [Int16](repeating: 0, count: Int(Self.frames))
        for i in 0..<Int(source.frameLength) {
            let value = source.format.channelCount == 2 ? (samples[0][i] + samples[1][i]) * 0.5 : samples[0][i]
            pcm[i] = value.isFinite ? Int16(min(1, max(-1, value)) * 32767).littleEndian : 0
        }
        let payload = Request(timestamp: sequence, buffer: pcm.withUnsafeBytes { Data($0) })
        let body = try JSONEncoder().encode(payload)
        let headers = "POST /test HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n"
            + "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
        let response = try exchange(port, Data(headers.utf8) + body)
        try Task.checkCancellation()
        let raw = try Self.decode(response)
        let count = (raw.count / 2 * Int(source.frameLength) + Int(Self.frames) - 1) / Int(Self.frames)
        raw.withUnsafeBytes { bytes in
            for i in 0..<count {
                let value = bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                mono[i] = Float(Int16(littleEndian: value)) / 32768
            }
        }
        output.frameLength = AVAudioFrameCount(count)
    }

    /// Return nil until the headers have arrived. A valid Content-Length frames
    /// the JSON even if a local server takes longer to close the TCP connection.
    static func header(_ data: Data) throws -> (body: Int, length: Int?)? {
        let invalid = QError("The local server returned an invalid or oversized HTTP response.")
        guard data.count <= responseLimit else { throw invalid }
        guard let delimiter = data.range(of: Data("\r\n\r\n".utf8)) else {
            if data.count > 16_384 { throw invalid }
            return nil
        }
        guard delimiter.lowerBound <= 16_384,
              let header = String(data: data[..<delimiter.lowerBound], encoding: .utf8) else {
            throw invalid
        }
        let fields = header.components(separatedBy: "\r\n")
        let status = fields[0].split(separator: " ")
        guard status.count >= 2, status[0] == "HTTP/1.1", status[1] == "200" else {
            throw QError("The local server rejected POST /test. Check that your w-okada version supports this API.")
        }
        var length: Int?
        for line in fields.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { throw QError("Invalid HTTP header from the local server.") }
            switch pair[0].lowercased() {
            case "content-length":
                let raw = pair[1].trimmingCharacters(in: .whitespaces)
                guard length == nil, raw.utf8.allSatisfy({ (48...57).contains($0) }),
                      let count = Int(raw), count <= responseLimit - delimiter.upperBound else { throw invalid }
                length = count
            case "transfer-encoding":
                throw QError("This server does not return the plain JSON response used by w-okada /test.")
            default: break
            }
        }
        return (delimiter.upperBound, length)
    }

    static func decode(_ data: Data) throws -> Data {
        guard let header = try header(data) else { throw QError("Incomplete HTTP response from the local server.") }
        let body = data[header.body...]
        if let length = header.length, length != body.count {
            throw QError("The local server returned an incomplete response.")
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: body),
              let pcm = Data(base64Encoded: reply.changedVoiceBase64),
              !pcm.isEmpty, pcm.count <= Int(frames) * 4, pcm.count.isMultiple(of: 2) else {
            throw QError("Expected changedVoiceBase64 with mono PCM16 audio. Check the loaded w-okada model.")
        }
        return pcm
    }
}

/// A numeric IPv4 socket has no URL resolution, redirect handling, proxy settings,
/// authentication, cookies or HTTP cache. The peer is always 127.0.0.1.
enum MicLoopback {
    static func endpoint(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        return address
    }

    static func post(port: UInt16, request: Data) throws -> Data {
        try Task.checkCancellation()
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw QError("Could not open a local connection.") }
        defer { Darwin.close(fd) }
        var flag: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw QError("Could not configure a local connection.")
        }
        var address = endpoint(port: port)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        let unavailable = QError("Cannot reach w-okada at 127.0.0.1:\(port). Start your local server and check the port.")
        if result != 0 {
            guard errno == EINPROGRESS else { throw unavailable }
            try wait(fd, for: POLLOUT, until: .now + .seconds(1))
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0,
                  socketError == 0 else { throw unavailable }
        }
        return try exchange(fd, request: request, until: .now + .seconds(2))
    }

    private static func wait(_ fd: Int32, for event: Int32, until deadline: ContinuousClock.Instant) throws {
        var item = pollfd(fd: fd, events: Int16(event), revents: 0)
        repeat {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw QError("The local w-okada server timed out.") }
            let ready = Darwin.poll(&item, 1, 50)
            if ready > 0 {
                try Task.checkCancellation()
                return
            }
            if ready < 0 && errno != EINTR { throw QError("The local connection was interrupted.") }
        } while true
    }

    static func exchange(_ fd: Int32, request: Data, until deadline: ContinuousClock.Instant) throws -> Data {
        try request.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { throw QError("Missing voice data.") }
            var written = 0
            while written < bytes.count {
                try wait(fd, for: POLLOUT, until: deadline)
                let sent = Darwin.send(fd, start.advanced(by: written), bytes.count - written, 0)
                if sent < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                guard sent > 0 else { throw QError("Could not send audio to the local server.") }
                written += sent
            }
        }
        var response = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        var parsedHeader = false
        var expectedSize: Int?
        while true {
            try wait(fd, for: POLLIN, until: deadline)
            let count = bytes.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
            guard count >= 0 else { throw QError("The local server interrupted the response.") }
            if count == 0 { return response }
            guard response.count + count <= MicAI.responseLimit else {
                throw QError("The local server exceeded the 256 KB response limit.")
            }
            response.append(contentsOf: bytes.prefix(count))
            if !parsedHeader, let header = try MicAI.header(response) {
                parsedHeader = true
                expectedSize = header.length.map { header.body + $0 }
            }
            if let expectedSize, response.count >= expectedSize { return response }
        }
    }
}
