import CoreImage
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import Vision

private struct PictureOptions {
    let label: String
    let values: [(key: String, title: String)]
    let initial: String
    let hint: String

    init(_ label: String, _ values: [(String, String)], _ initial: String, _ hint: String) {
        self.label = label
        self.values = values
        self.initial = initial
        self.hint = hint
    }

    static func forTool(_ id: String) -> PictureOptions {
        switch id {
        case "rotate":
            return Self("Transform", [("left", "90° left"), ("right", "90° right"), ("half", "180°"), ("mirror", "Mirror")],
                        "right", "Mirror swaps the left and right sides.")
        case "cutout":
            return Self("", [], "", "Your photo stays on this Mac. A distinct subject works best.")
        case "convert":
            return Self("Output format", [("jpg", "JPG"), ("png", "PNG"), ("webp", "WebP")],
                        "png", "PNG and WebP preserve transparency. JPG fills transparent areas with white.")
        case "resize":
            return Self("Longest edge", [], "1080", "Keeps the aspect ratio. Smaller images stay at their original size.")
        case "crop":
            return Self("Aspect ratio", [("square", "1:1"), ("wide", "16:9"), ("tall", "9:16"), ("post", "4:5")],
                        "square", "The crop is centered on the image.")
        case "effects":
            return Self("Filter", [("gray", "Gray"), ("warm", "Warm"), ("negative", "Invert")],
                        "gray", "Apply the filter to the entire image.")
        case "blur":
            return Self("Blur", [("2", "Low"), ("5", "Medium"), ("10", "High")],
                        "5", "Soften the entire image with a Gaussian blur.")
        case "jpeg":
            return Self("Quality", [("55", "55%"), ("75", "75%"), ("90", "90%")],
                        "75", "Lower quality usually makes a smaller file. Transparent areas turn white.")
        case "pixel":
            return Self("Block size", [("6", "6 px"), ("12", "12 px"), ("24", "24 px")],
                        "12", "Larger blocks hide more detail.")
        case "sharpen":
            return Self("Strength", [("1", "Low"), ("2", "Medium"), ("4", "High")],
                        "1", "Sharper edges bring out more detail.")
        case "avatar":
            return Self("Diameter", [("128", "128 px"), ("256", "256 px"), ("512", "512 px")],
                        "256", "Place a circular crop at the center and leave the corners transparent.")
        case "border":
            return Self("Width", [("8", "8 px"), ("16", "16 px"), ("32", "32 px")],
                        "16", "Add a white margin on all four sides and fill transparent areas with white.")
        default:
            return Self("", [], "", "")
        }
    }
}

struct PictureRevision: Equatable {
    let size: Int
    let modified: Date?
    let fileID: UInt64?

    init(_ url: URL) throws {
        guard url.isFileURL else { throw QError("Choose a local image file.") }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        modified = attributes[.modificationDate] as? Date
        fileID = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    func verify(_ url: URL) throws {
        guard try self == PictureRevision(url) else {
            throw QError("The original image changed. Choose it again to refresh the preview.")
        }
    }
}

struct PictureAsset {
    let thumbnail: CGImage
    let width: Int
    let height: Int
    let byteCount: Int
    let format: String
    let hasAlpha: Bool
    let color: String
    let depth: Int?
    let frames: Int
    let revision: PictureRevision?

    var dimensions: String { "\(width) × \(height) px" }
    var fileSize: String { ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file) }
    var ratio: String {
        var a = width, b = height
        while b != 0 { (a, b) = (b, a % b) }
        return "\(width / a):\(height / a)"
    }

    var details: [(name: String, value: String)] {
        let pixels = Double(width * height) / 1_000_000
        var rows = [
            ("Dimensions", dimensions), ("Aspect ratio", ratio),
            ("Megapixels", pixels < 0.01 ? "< 0.01 MP" : String(format: "%.2f MP", pixels)),
            ("Format", format), ("File size", fileSize),
            ("Alpha channel", hasAlpha ? "Yes" : "No"), ("Color space", color)
        ]
        if let depth { rows.append(("Bit depth", "\(depth) bits per channel")) }
        if frames > 1 { rows.append(("Frames", "\(frames)")) }
        return rows
    }
}

struct PictureDraft {
    let preview: PictureAsset
    let bytes: Data
    let ext: String
    let source: PictureRevision

    func sizeChange(from original: PictureAsset) -> String? {
        guard original.byteCount > 0 else { return nil }
        let change = Double(bytes.count - original.byteCount) / Double(original.byteCount)
        if abs(change) < 0.0005 { return "Similar size" }
        let percent = abs(change).formatted(.percent.precision(.fractionLength(1)))
        return percent + (change > 0 ? " larger" : " smaller")
    }
}

struct PictureDetail {
    let original: CGImage
    let preview: CGImage
}

/// Serialize full-resolution renders so quick option changes cannot stack large decodes.
actor PictureRenderer {
    private static let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
    // Compile the Core Image pipeline on this actor when first used, never while building the view.
    private lazy var context = CIContext(options: [.workingColorSpace: Self.rgb, .outputColorSpace: Self.rgb, .cacheIntermediates: false])
    private let temporaryDirectory: URL

    init(temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        self.temporaryDirectory = temporaryDirectory
    }

    private struct Input {
        let source: CGImageSource
        let properties: [CFString: Any]
        let orientation: CGImagePropertyOrientation
        let format: String
        let width: Int
        let height: Int

        init(_ source: CGImageSource?, formatOverride: String? = nil) throws {
            guard let source, CGImageSourceGetCount(source) > 0,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = properties[kCGImagePropertyPixelWidth] as? Int,
                  let h = properties[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else {
                throw QError("Could not read the image. Choose a supported image file.")
            }
            guard w <= 400_000_000 / h else { throw QError("Choose an image up to 400 megapixels.") }
            let raw = (properties[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
            self.source = source
            self.properties = properties
            let ext = (CGImageSourceGetType(source) as String?).flatMap { UTType($0)?.preferredFilenameExtension }
            format = formatOverride ?? ext?.uppercased() ?? "Image"
            orientation = CGImagePropertyOrientation(rawValue: raw) ?? .up
            let swapped = orientation.rawValue >= 5
            width = swapped ? h : w
            height = swapped ? w : h
        }

        func inspect(bytes: Int, revision: PictureRevision? = nil) throws -> PictureAsset {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 900,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw QError("Could not make a preview of this image.")
            }
            let color = properties[kCGImagePropertyProfileName] as? String
                ?? properties[kCGImagePropertyColorModel] as? String ?? "Unknown"
            let alpha = properties[kCGImagePropertyHasAlpha] as? Bool
                ?? [.first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly].contains(thumb.alphaInfo)
            return PictureAsset(thumbnail: thumb, width: width, height: height, byteCount: bytes,
                                format: format, hasAlpha: alpha, color: color,
                                depth: properties[kCGImagePropertyDepth] as? Int, frames: CGImageSourceGetCount(source),
                                revision: revision)
        }

        func decode(downsampling: Bool = false) throws -> CIImage {
            try PictureRenderer.checkEditingSize(width, height)
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw QError("Could not decode the first frame of the image.")
            }
            let oriented: CIImage
            if !downsampling, CGImageSourceGetType(source) as String? == UTType.jpeg.identifier {
                // Use the same RGB conversion as ImageIO display. Sending compressed JPEG
                // directly to Core Image can shift chroma at edges even in lossless operations.
                let w = image.width, h = image.height
                var bytes = Data(count: w * h * 4)
                try bytes.withUnsafeMutableBytes { buffer in
                    guard let context = CGContext(data: buffer.baseAddress, width: w, height: h,
                                                  bitsPerComponent: 8, bytesPerRow: w * 4, space: PictureRenderer.rgb,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                        throw QError("Could not prepare the JPEG for editing.")
                    }
                    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
                oriented = CIImage(bitmapData: bytes, bytesPerRow: w * 4, size: CGSize(width: w, height: h),
                                   format: .RGBA8, colorSpace: PictureRenderer.rgb).oriented(orientation)
            } else {
                oriented = CIImage(cgImage: image).oriented(orientation)
            }
            return oriented.transformed(by: .init(translationX: -oriented.extent.minX, y: -oriented.extent.minY))
        }
    }

    // Reserve room for both the source and the result, including a border on a very thin image.
    private static func checkEditingSize(_ width: Int, _ height: Int) throws {
        guard width > 0, height > 0, width <= 400_000_000 / height,
              UInt64(width * height) * 32 <= ProcessInfo.processInfo.physicalMemory / 2 else {
            throw QError("This image needs more memory than is available for editing. Choose a smaller image.")
        }
    }

    private static func hasJPEGImageEnd(_ data: Data) -> Bool {
        guard let end = data.range(of: Data([0xff, 0xd9]), options: .backwards) else { return false }
        if end.upperBound == data.endIndex { return true }
        // A JPEG can have trailing data. Skip the header segments to ensure the end marker
        // belongs to the main image, not a thumbnail embedded in an EXIF segment.
        var index = 2
        while index < end.lowerBound && data[index] == 0xff {
            repeat { index += 1 } while index < end.lowerBound && data[index] == 0xff
            guard index + 2 < end.lowerBound else { return false }
            let marker = data[index]
            index += 1
            if marker == 0x01 || (0xd0...0xd7).contains(marker) { continue }
            let length = Int(data[index]) * 256 + Int(data[index + 1])
            guard length >= 2, length <= end.lowerBound - index else { return false }
            if marker == 0xda { return true } // Start of scan
            index += length
        }
        return false
    }

    private func read(_ url: URL) async throws -> Input {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw QError("Choose a local image file.")
        }
        let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        let type = source.flatMap { CGImageSourceGetType($0) as String? }
        // ImageIO can report a partial scan as complete and fill missing rows with blank pixels.
        if type == UTType.png.identifier || type == UTType.jpeg.identifier {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let pngEnd = Data([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]) // IEND
            let complete = type == UTType.png.identifier
                ? data.range(of: pngEnd, options: .backwards) != nil
                : Self.hasJPEGImageEnd(data)
            guard complete else {
                throw QError("The image file is incomplete. Choose an intact copy.")
            }
        }
        do {
            return try Input(source)
        } catch {
            // Some macOS decoders return no dimensions for valid 16,384 px lossless WebP images.
            guard type == UTType.webP.identifier, let source,
                  (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] == nil
            else { throw error }
            let directory = try scratchDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let path = try await Q.run("quant-mac-engine", ["convert", url.path, "png", directory.path])
            let png = try Data(contentsOf: URL(fileURLWithPath: path))
            return try Input(CGImageSourceCreateWithData(png as CFData, nil), formatOverride: "WEBP")
        }
    }

    func inspect(_ url: URL) async throws -> PictureAsset {
        try Task.checkCancellation()
        let revision = try PictureRevision(url)
        let input = try await read(url)
        return try autoreleasepool { try input.inspect(bytes: revision.size, revision: revision) }
    }

    func render(_ url: URL, tool: String, option: String, matching expected: PictureRevision? = nil) async throws -> PictureDraft {
        try Task.checkCancellation()
        let settings = PictureOptions.forTool(tool)
        if !settings.values.isEmpty && !settings.values.contains(where: { $0.key == option }) {
            throw QError("Choose a valid setting.")
        }
        let ext = tool == "convert" ? option : (tool == "jpeg" ? "jpg" : "png")
        let revision = try expected ?? PictureRevision(url)
        if expected != nil { try revision.verify(url) }
        let input = try await read(url)
        defer { if Task.isCancelled { context.clearCaches() } }
        let data = try autoreleasepool {
            if ext == "webp" && max(input.width, input.height) > 16_384 {
                throw QError("WebP supports a maximum width and height of 16,384 px. Resize the image first.")
            }
            if ext == "jpg" && max(input.width, input.height) > 65_535 {
                throw QError("JPEG supports a maximum width and height of 65,535 px. Resize the image first.")
            }
            let downsampling = tool == "avatar" || (tool == "resize" && (Int(option) ?? 0) < max(input.width, input.height))
            let original = try input.decode(downsampling: downsampling)
            try Task.checkCancellation()
            let output = try transform(original, tool: tool, option: option)
            try Task.checkCancellation()
            return try encode(output, jpeg: ext == "jpg", quality: tool == "jpeg" ? (Double(option) ?? 75) / 100 : 0.92)
        }
        try Task.checkCancellation()
        try revision.verify(url)
        if ext == "webp" { return try await webP(from: data, source: revision) }
        // Decode the actual export so JPEG quality, dimensions and file size match what the user saves.
        let preview = try Input(CGImageSourceCreateWithData(data as CFData, nil)).inspect(bytes: data.count)
        return PictureDraft(preview: preview, bytes: data, ext: ext, source: revision)
    }

    /// Compare the same display-oriented area of the source and the actual encoded result.
    /// Only the two small crops are retained after this optional inspection.
    func detail(_ url: URL, draft: PictureDraft, focus: CGPoint) async throws -> PictureDetail {
        try Task.checkCancellation()
        try draft.source.verify(url)
        let input = try await read(url)
        let output = try Input(CGImageSourceCreateWithData(draft.bytes as CFData, nil))
        guard input.width == output.width, input.height == output.height else {
            throw QError("The image size changed. Choose the file again to compare details.")
        }
        let w = min(192, input.width), h = min(128, input.height)
        let x = max(0, min(input.width - w, Int(focus.x * CGFloat(input.width)) - w / 2))
        let y = max(0, min(input.height - h, Int(focus.y * CGFloat(input.height)) - h / 2))
        let region = CGRect(x: x, y: input.height - y - h, width: w, height: h)
        func crop(_ source: Input) throws -> CGImage {
            try Task.checkCancellation()
            return try autoreleasepool {
                guard let full = CGImageSourceCreateImageAtIndex(source.source, 0, nil),
                      let target = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: Self.rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                    throw QError("Could not load a close-up of this area.")
                }
                let frame = CGRect(x: 0, y: 0, width: full.width, height: full.height)
                let transform = CIImage.clear.cropped(to: frame).orientationTransform(for: source.orientation)
                target.translateBy(x: -region.minX, y: -region.minY)
                target.concatenate(transform)
                target.draw(full, in: frame)
                guard let image = target.makeImage() else {
                    throw QError("Could not load a close-up of this area.")
                }
                return image
            }
        }
        return try PictureDetail(original: crop(input), preview: crop(output))
    }

    func save(_ draft: PictureDraft, stem: String) throws -> URL {
        try Task.checkCancellation()
        let destination = try Q.uniqueOutput(stem, ext: draft.ext)
        try draft.bytes.write(to: destination, options: .withoutOverwriting)
        return destination
    }

    private func transform(_ image: CIImage, tool: String, option: String) throws -> CIImage {
        let frame = image.extent
        let width = Int(frame.width), height = Int(frame.height)
        let amount = Int(option) ?? 0
        switch tool {
        case "rotate":
            let turns: [String: CGImagePropertyOrientation] = [
                "left": .left, "right": .right, "half": .down, "mirror": .upMirrored
            ]
            guard let orientation = turns[option] else { throw QError("Choose a rotation.") }
            return image.oriented(orientation)
        case "cutout":
            return try removeBackground(image)
        case "jpeg", "convert":
            return image
        case "resize":
            guard (16...16384).contains(amount) else { throw QError("Enter a longest edge from 16 to 16,384 px.") }
            let scale = min(1, CGFloat(amount) / max(frame.width, frame.height))
            return scale == 1 ? image : resize(image, width: max(1, (frame.width * scale).rounded()),
                                               height: max(1, (frame.height * scale).rounded()))
        case "crop", "avatar":
            let ratios = ["square": (1, 1), "wide": (16, 9), "tall": (9, 16), "post": (4, 5)]
            let (a, b) = ratios[option] ?? (1, 1)
            let w = max(1, min(width, height * a / b)), h = max(1, min(height, width * b / a))
            let crop = CGRect(x: (width - w) / 2, y: (height - h + 1) / 2, width: w, height: h)
            let centered = image.cropped(to: crop).transformed(by: .init(translationX: -crop.minX, y: -crop.minY))
            if tool == "crop" { return centered }
            let side = CGFloat(amount), radius = side / 2
            let square = resize(centered, width: side, height: side)
            guard let mask = CIFilter(name: "CIRadialGradient", parameters: [
                kCIInputCenterKey: CIVector(x: radius, y: radius),
                "inputRadius0": radius - 0.5, "inputRadius1": radius + 0.5,
                "inputColor0": CIColor.white, "inputColor1": CIColor.black
            ])?.outputImage else { throw QError("Could not create the circular mask.") }
            return masked(square, with: mask.cropped(to: square.extent))
        case "effects":
            switch option {
            case "negative": return image.applyingFilter("CIColorInvert")
            case "warm":
                return image.applyingFilter("CITemperatureAndTint", parameters: [
                    "inputNeutral": CIVector(x: 6500, y: 0),
                    "inputTargetNeutral": CIVector(x: 6000, y: 0)
                ]).applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.04])
            default: return image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
            }
        case "blur":
            return image.clampedToExtent().applyingGaussianBlur(sigma: Double(amount)).cropped(to: frame)
        case "pixel":
            return try pixelated(image, block: amount)
        case "sharpen":
            return image.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: amount, kCIInputIntensityKey: 1
            ]).cropped(to: frame)
        case "border":
            let margin = CGFloat(amount)
            let background = CIImage(color: .white).cropped(to: frame.insetBy(dx: -margin, dy: -margin))
            return image.composited(over: background)
        default:
            throw QError("This image operation is unavailable.")
        }
    }

    /// Average premultiplied samples per tile. The last row or column can be shorter
    /// than the selected block size, including a one-pixel panorama.
    private func pixelated(_ image: CIImage, block: Int) throws -> CIImage {
        let width = Int(image.extent.width), height = Int(image.extent.height)
        let columns = (width + block - 1) / block, rows = (height + block - 1) / block
        var pixels = [SIMD4<UInt8>](repeating: .zero, count: width * height)
        pixels.withUnsafeMutableBytes { bytes in
            context.render(image, toBitmap: bytes.baseAddress!, rowBytes: width * 4,
                           bounds: image.extent, format: .RGBA8, colorSpace: Self.rgb)
        }
        var grid = [SIMD4<UInt8>](repeating: .zero, count: columns * rows)
        for row in 0..<rows {
            try Task.checkCancellation()
            let ys = (row * block)..<min(height, (row + 1) * block)
            for column in 0..<columns {
                let xs = (column * block)..<min(width, (column + 1) * block)
                var total = SIMD4<UInt32>.zero
                for y in ys {
                    for x in xs { total &+= SIMD4<UInt32>(truncatingIfNeeded: pixels[y * width + x]) }
                }
                let count = UInt32(xs.count * ys.count)
                grid[row * columns + column] = SIMD4<UInt8>(truncatingIfNeeded: (total &+ count / 2) / count)
            }
        }
        let small = CIImage(bitmapData: grid.withUnsafeBytes { Data($0) }, bytesPerRow: columns * 4,
                            size: CGSize(width: columns, height: rows), format: .RGBA8, colorSpace: Self.rgb)
        let scale = CGFloat(block)
        let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: 0, ty: CGFloat(height - rows * block))
        return small.samplingNearest().transformed(by: transform).cropped(to: image.extent)
    }

    private func resize(_ image: CIImage, width: CGFloat, height: CGFloat) -> CIImage {
        let sx = width / image.extent.width, sy = height / image.extent.height
        return image.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: sy, kCIInputAspectRatioKey: sx / sy
        ]).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private func masked(_ image: CIImage, with mask: CIImage) -> CIImage {
        image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.clear.cropped(to: image.extent),
            kCIInputMaskImageKey: mask
        ]).cropped(to: image.extent)
    }

    private func removeBackground(_ image: CIImage) throws -> CIImage {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        try handler.perform([request])
        try Task.checkCancellation()
        guard let result = request.results?.first, !result.allInstances.isEmpty else {
            throw QError("No foreground was detected. Try a photo with a distinct subject.")
        }
        let buffer = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
        return masked(image, with: CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()]))
    }

    private func encode(_ image: CIImage, jpeg: Bool, quality: Double) throws -> Data {
        let frame = image.extent
        try Self.checkEditingSize(Int(frame.width), Int(frame.height))
        let output = jpeg ? image.composited(over: CIImage(color: .white).cropped(to: frame)) : image
        guard let rendered = context.createCGImage(output, from: frame, format: .RGBA8, colorSpace: Self.rgb) else {
            throw QError("Could not render the image. Try a smaller image.")
        }
        try Task.checkCancellation()
        let bytes = NSMutableData()
        let type = jpeg ? UTType.jpeg : UTType.png
        guard let writer = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil) else {
            throw QError("This image format cannot be written.")
        }
        let properties: [CFString: Any] = jpeg ? [kCGImageDestinationLossyCompressionQuality: quality] : [:]
        CGImageDestinationAddImage(writer, rendered, properties as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw QError("Could not encode the image.") }
        return bytes as Data
    }

    private func scratchDirectory() throws -> URL {
        let directory = temporaryDirectory.appendingPathComponent("QUANT-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    /// The bundled encoder accepts PNG, including input normalized from HEIC and TIFF.
    private func webP(from png: Data, source: PictureRevision) async throws -> PictureDraft {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("image.png")
        try png.write(to: input, options: .withoutOverwriting)
        let path = try await Q.run("quant-mac-engine", ["convert", input.path, "webp", directory.path])
        let url = URL(fileURLWithPath: path)
        let data = try Data(contentsOf: url)
        let preview = try await read(url).inspect(bytes: data.count)
        return PictureDraft(preview: preview, bytes: data, ext: "webp", source: source)
    }
}

struct PicturePanel: View {
    let id: String
    private let options: PictureOptions
    private static let renderer = PictureRenderer()

    private struct Selection: Equatable {
        let url: URL
        let token = UUID()
    }
    private struct Request: Equatable {
        let selection: Selection
        let option: String
    }
    private struct DetailRequest: Equatable {
        let job: Request
        let focus: CGPoint
    }

    @State private var choice: String
    @State private var settingChanged = false
    @State private var selection: Selection?
    @State private var original: PictureAsset?
    @State private var draft: PictureDraft?
    @State private var focus: CGPoint?
    @State private var detail: PictureDetail?
    @State private var detailError: String?
    @State private var failure: String?
    @State private var saved: URL?
    @State private var saving = false
    @State private var targeted = false

    init(id: String) {
        self.id = id
        options = PictureOptions.forTool(id)
        _choice = State(initialValue: options.initial)
    }

    private var valid: Bool { id != "resize" || (16...16384).contains(Int(choice) ?? 0) }
    private var request: Request? {
        guard id != "imageinfo", valid, original != nil, let selection else { return nil }
        return Request(selection: selection, option: choice)
    }
    private var canInspect: Bool {
        guard let original, original.width > 192 || original.height > 128 else { return false }
        return ["jpeg", "blur", "sharpen", "pixel", "effects", "cutout"].contains(id)
            || (id == "convert" && choice == "jpg")
    }
    private var detailRequest: DetailRequest? {
        guard canInspect, let focus, let request, draft != nil else { return nil }
        return DetailRequest(job: request, focus: focus)
    }
    private var action: String {
        switch id {
        case "jpeg": return "Save JPG"
        case "cutout": return "Save transparent PNG"
        case "convert": return "Save \(choice == "webp" ? "WebP" : choice.uppercased())"
        default: return "Save PNG"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            input
                .disabled(saving)
                .overlay {
                    if targeted {
                        RoundedRectangle(cornerRadius: 10).stroke(.tint, lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard !saving, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
                    select(url)
                    return true
                } isTargeted: { hovering in
                    targeted = hovering && !saving
                }
            if id != "imageinfo" {
                controls.disabled(saving)
                HStack(spacing: 12) {
                    Button(action, action: { saving = true })
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(saving || draft == nil || !valid)
                    if saving {
                        ProgressView().controlSize(.small)
                        Text("Saving…").foregroundStyle(.secondary)
                    } else {
                        Text("Saves a copy. The original stays untouched.").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).textSelection(.enabled)
            }
            if let saved { ResultFile(url: saved) }
        }
        .task(id: selection) { await load(selection) }
        .task(id: request) { await preview(request) }
        .task(id: detailRequest) { await inspectArea(detailRequest) }
        .task(id: saving) { if saving { await save() } }
    }

    @ViewBuilder private var input: some View {
        if let selection {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "photo").foregroundStyle(.secondary)
                        Text(selection.url.lastPathComponent).fontWeight(.medium)
                            .lineLimit(1).truncationMode(.middle).help(selection.url.path)
                        Spacer(minLength: 4)
                        Button("Change…", action: choose)
                        Button { select(nil) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Remove selected image")
                    }
                    if let original {
                        Divider()
                        if id == "imageinfo" {
                            information(original)
                        } else {
                            HStack(alignment: .top, spacing: 16) {
                                thumbnail(original, title: "Original", area: detail?.original)
                                if let draft {
                                    thumbnail(draft.preview, title: "Preview", area: detail?.preview)
                                } else {
                                    VStack(spacing: 8) {
                                        if valid && failure == nil {
                                            ProgressView().controlSize(.small)
                                            Text(id == "cutout" ? "Finding the subject…" : "Preparing preview…")
                                        } else {
                                            Text(valid ? "Preview unavailable" : "Enter a valid size")
                                        }
                                    }
                                    .font(.callout).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, minHeight: 178)
                                }
                            }
                            comparisonControls(original)
                            if original.frames > 1 {
                                Text("This image has \(original.frames) frames. Only the first frame will be saved.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            if (original.depth ?? 8) > 8 {
                                Text("The copy uses 8-bit sRGB. Some color detail may be lost.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            if choice == "webp" && max(original.width, original.height) == 16_384 {
                                Text("Some apps cannot display WebP at 16,384 px. Resize first for wider compatibility.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    } else if failure == nil {
                        ProgressView("Opening image…").controlSize(.small)
                            .frame(maxWidth: .infinity, minHeight: 130)
                    }
                }
                .padding(8)
            }
        } else {
            Button(action: choose) {
                VStack(spacing: 9) {
                    Image(systemName: "photo.badge.plus")
                        .font(.system(size: 28, weight: .medium)).foregroundStyle(.tint)
                    Text("Choose or drop an image").font(.headline)
                    Text("PNG, JPG, HEIC, WebP, BMP, GIF or TIFF").font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: id == "imageinfo" ? 260 : 170)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.4), style: StrokeStyle(dash: [5, 4]))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func information(_ asset: PictureAsset) -> some View {
        HStack(spacing: 18) {
            PictureThumbnail(image: asset.thumbnail).frame(maxWidth: .infinity).frame(height: 228)
                .accessibilityLabel("Selected image")
            VStack(alignment: .leading, spacing: 12) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
                    ForEach(asset.details, id: \.name) { row in
                        GridRow {
                            Text(row.name).foregroundStyle(.secondary)
                            Text(row.value).lineLimit(2).help(row.value)
                        }
                    }
                }
                .textSelection(.enabled)
                Button("Copy details") {
                    Q.copy(asset.details.map { "\($0.name)\t\($0.value)" }.joined(separator: "\n"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func comparisonControls(_ original: PictureAsset) -> some View {
        if canInspect || id == "jpeg" {
            HStack(spacing: 10) {
                if canInspect {
                    Button(focus == nil ? "Compare detail" : "Fit images") {
                        inspectPoint(focus == nil ? CGPoint(x: 0.5, y: 0.5) : nil)
                    }
                    .disabled(draft == nil && focus == nil)
                    .controlSize(.small)
                    if let detail {
                        Text("Same \(detail.original.width) × \(detail.original.height) px area")
                    } else if focus != nil && draft != nil {
                        ProgressView().controlSize(.small)
                        Text("Loading detail…")
                    } else {
                        Text("Click either image to inspect a point.")
                    }
                }
                Spacer(minLength: 0)
                if id == "jpeg", let draft, let change = draft.sizeChange(from: original) {
                    Text(change).fontWeight(.medium)
                        .foregroundStyle(draft.bytes.count > original.byteCount ? Color.orange : .primary)
                }
            }
            .font(.callout).foregroundStyle(.secondary)
            if let detailError { Text(detailError).font(.callout).foregroundStyle(.orange) }
        }
    }

    private func thumbnail(_ asset: PictureAsset, title: String, area: CGImage?) -> some View {
        VStack(spacing: 7) {
            PictureThumbnail(image: area ?? asset.thumbnail, enlarged: area != nil)
                .overlay {
                    if canInspect, area == nil, draft != nil {
                        GeometryReader { proxy in
                            Color.clear.contentShape(Rectangle()).onTapGesture { location in
                                inspectPoint(CGPoint(x: location.x / max(1, proxy.size.width),
                                                     y: location.y / max(1, proxy.size.height)))
                            }
                        }
                    }
                }
                .frame(height: 154).accessibilityLabel(title)
            Text(title).fontWeight(.medium)
            Text("\(asset.dimensions)  ·  \(asset.fileSize)")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var controls: some View {
        let binding = Binding(get: { choice }, set: { value in
            guard value != choice else { return }
            choice = value
            settingChanged = true
            draft = nil
            inspectPoint(canInspect ? focus : nil)
            saved = nil
            if original != nil { failure = nil }
        })
        return VStack(alignment: .leading, spacing: 8) {
            if id == "resize" {
                HStack(spacing: 8) {
                    Text(options.label).fontWeight(.medium)
                    TextField("1080", text: binding)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 92)
                        .accessibilityLabel("Longest edge in pixels")
                    Text("px").foregroundStyle(.secondary)
                    Spacer()
                    ForEach(["720", "1080", "1920"], id: \.self) { preset in
                        Button(preset) { binding.wrappedValue = preset }
                    }
                }
                if !valid {
                    Text("Enter a whole number from 16 to 16,384 px.").foregroundStyle(.orange)
                }
            } else if !options.values.isEmpty {
                Text(options.label).fontWeight(.medium)
                Picker(options.label, selection: binding) {
                    ForEach(options.values, id: \.key) { value in
                        Text(value.title).tag(value.key)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            Text(options.hint).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func choose() {
        Q.pickFile([.image]) { select($0) }
    }

    private func select(_ url: URL?) {
        selection = url.map { Selection(url: $0) }
        settingChanged = false
        original = nil
        draft = nil
        inspectPoint(nil)
        saved = nil
        failure = nil
    }

    private func inspectPoint(_ point: CGPoint?) {
        focus = point
        detail = nil
        detailError = nil
    }

    private func inspectArea(_ key: DetailRequest?) async {
        guard let key, let draft else { return }
        do {
            let pair = try await Self.renderer.detail(key.job.selection.url, draft: draft, focus: key.focus)
            guard !Task.isCancelled, detailRequest == key else { return }
            detail = pair
        } catch {
            guard !Task.isCancelled, detailRequest == key else { return }
            inspectPoint(nil)
            detailError = error.localizedDescription
        }
    }

    private func load(_ selected: Selection?) async {
        guard let selected else { return }
        do {
            let asset = try await Self.renderer.inspect(selected.url)
            guard !Task.isCancelled, selection == selected else { return }
            original = asset
        } catch {
            if !Task.isCancelled, selection == selected { failure = error.localizedDescription }
        }
    }

    private func preview(_ job: Request?) async {
        guard let job, let original else { return }
        do {
            // Start immediately for a new file. Coalesce successive edits before an expensive full render.
            if settingChanged { try await Task.sleep(for: .milliseconds(id == "resize" ? 300 : 200)) }
            let output = try await Self.renderer.render(job.selection.url, tool: id, option: job.option,
                                                        matching: original.revision)
            guard !Task.isCancelled, request == job else { return }
            draft = output
        } catch {
            if !Task.isCancelled, request == job { failure = error.localizedDescription }
        }
    }

    private func save() async {
        defer { saving = false }
        guard let draft, let selection else { return }
        failure = nil
        saved = nil
        do {
            let stem = selection.url.deletingPathExtension().lastPathComponent
            let url = try await Self.renderer.save(draft, stem: "\(stem) - \(id)")
            if !Task.isCancelled { saved = url }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

private struct PictureThumbnail: View {
    let image: CGImage
    var enlarged = false

    var body: some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(enlarged ? .none : .high)
            .scaledToFit()
            .background {
                Canvas { context, size in
                    let step: CGFloat = 9
                    var tiles = Path()
                    for row in 0..<Int(ceil(size.height / step)) {
                        for column in stride(from: row % 2, to: Int(ceil(size.width / step)), by: 2) {
                            tiles.addRect(CGRect(x: CGFloat(column) * step, y: CGFloat(row) * step,
                                                 width: step, height: step))
                        }
                    }
                    context.fill(tiles, with: .color(.secondary.opacity(0.22)))
                }
                .background(.secondary.opacity(0.08))
                .clipped()
            }
            .accessibilityElement(children: .ignore)
    }
}
