// Build with Sources/{Shared,Pictures}.swift. Pass -outputDirectory /absolute/scratch/path.
// Place quant-mac-engine in tools/ next to the test executable for WebP.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
struct PictureTests {
    static let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
    static let alpha = CGImageAlphaInfo.premultipliedLast.rawValue

    static func check(_ condition: Bool, _ why: String) throws {
        if !condition { throw QError("Picture test failed — \(why)") }
    }

    static func fixture(_ url: URL, type: UTType = .png, orientation: Int = 1, subject: Bool = false) throws {
        guard let context = CGContext(data: nil, width: 320, height: 240, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: rgb, bitmapInfo: alpha),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString,
                                                          type == .gif ? 2 : 1, nil) else {
            throw QError("Could not prepare an image fixture.")
        }
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 240)
        if subject {
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(bounds)
            context.setFillColor(red: 0.1, green: 0.25, blue: 0.65, alpha: 1)
            context.fillEllipse(in: CGRect(x: 80, y: 40, width: 160, height: 160))
            context.setFillColor(red: 0.75, green: 0.9, blue: 1, alpha: 1)
            context.fillEllipse(in: CGRect(x: 107, y: 135, width: 32, height: 38))
        } else {
            for (index, color) in [[0.8, 0.1, 0.1], [0.1, 0.8, 0.1], [0.1, 0.1, 0.8], [0.8, 0.8, 0.1]].enumerated() {
                context.setFillColor(red: color[0], green: color[1], blue: color[2], alpha: 1)
                context.fill(CGRect(x: (index % 2) * 160, y: 120 - (index / 2) * 120, width: 160, height: 120))
            }
            if type != .jpeg { context.clear(CGRect(x: 0, y: 220, width: 20, height: 20)) }
        }
        let properties = [kCGImagePropertyOrientation: orientation] as CFDictionary
        CGImageDestinationAddImage(dest, context.makeImage()!, properties)
        if type == .gif {
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            context.fill(bounds)
            CGImageDestinationAddImage(dest, context.makeImage()!, nil)
        }
        try check(CGImageDestinationFinalize(dest), "Create fixture \(url.lastPathComponent)")
    }

    static func sample(_ image: CGImage, _ x: Int, _ y: Int) -> [Int] {
        let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))!
        var values = [UInt8](repeating: 0, count: 4)
        values.withUnsafeMutableBytes { bytes in
            let ctx = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: rgb, bitmapInfo: alpha)!
            ctx.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return values.map { Int($0) }
    }

    static func main() async {
        do {
            try await run()
        } catch {
            print(error.localizedDescription)
            exit(EXIT_FAILURE)
        }
    }

    static func run() async throws {
        guard let flag = CommandLine.arguments.firstIndex(of: "-outputDirectory"), flag + 1 < CommandLine.arguments.count,
              CommandLine.arguments[flag + 1].hasPrefix("/"), Q.outputDirectory.path == CommandLine.arguments[flag + 1] else {
            throw QError("Provide -outputDirectory and an absolute scratch directory.")
        }
        let root = Q.outputDirectory.appendingPathComponent("picture-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("Foto #1 & Ž.png")
        let renderer = PictureRenderer(temporaryDirectory: root)
        try fixture(src)
        let original = try Data(contentsOf: src)
        let info = try await renderer.inspect(src)
        try check(info.ratio == "4:3" && info.hasAlpha && info.byteCount == original.count, "Image info")
        let red = sample(info.thumbnail, 40, 40)
        let green = sample(info.thumbnail, 260, 40)
        let blue = sample(info.thumbnail, 40, 180)
        let yellow = sample(info.thumbnail, 260, 180)
        func render(_ tool: String, _ option: String, _ w: Int = 320, _ h: Int = 240) async throws -> PictureDraft {
            let result = try await renderer.render(src, tool: tool, option: option)
            let image = result.preview
            try check(image.width == w && image.height == h && image.byteCount == result.bytes.count,
                      "\(tool) \(option) dimensions \(image.dimensions) and byte count")
            return result
        }
        for (key, color) in [("left", green), ("right", blue), ("half", yellow), ("mirror", green)] {
            let turn = key == "left" || key == "right"
            let image = try await render("rotate", key, turn ? 240 : 320, turn ? 320 : 240)
            try check(sample(image.preview.thumbnail, 40, 40) == color, "Rotation \(key)")
        }
        for (key, w, h) in [("square", 240, 240), ("wide", 320, 180), ("tall", 135, 240), ("post", 192, 240)] {
            _ = try await render("crop", key, w, h)
        }
        let scaled = try await render("resize", "100", 100, 75)
        try check(sample(scaled.preview.thumbnail, 20, 20) == red, "Downscale pixels")
        _ = try await render("resize", "1080")
        for size in [128, 256, 512] {
            let avatar = try await render("avatar", String(size), size, size)
            try check(sample(avatar.preview.thumbnail, 0, 0)[3] == 0, "Avatar corners")
            try check(sample(avatar.preview.thumbnail, size/2, size/2)[3] == 255, "Avatar center")
        }
        for size in [8, 16, 32] {
            let border = try await render("border", String(size), 320 + size * 2, 240 + size * 2)
            try check(sample(border.preview.thumbnail, 0, 0) == [255, 255, 255, 255], "White border")
            try check(sample(border.preview.thumbnail, size + 8, size + 8) == [255, 255, 255, 255], "White fill")
            try check(sample(border.preview.thumbnail, size + 40, size + 40) == red, "Border alignment")
        }
        let gray = try await render("effects", "gray")
        try check(Set(sample(gray.preview.thumbnail, 40, 40).prefix(3)).count == 1, "Gray channels")
        let negative = try await render("effects", "negative")
        try check(sample(negative.preview.thumbnail, 40, 40)[0] == 255 - red[0], "Inversion")
        let warm = try await render("effects", "warm")
        try check(sample(warm.preview.thumbnail, 40, 40) != red, "Warm filter")
        for (tool, values) in [("blur", ["2", "5", "10"]), ("sharpen", ["1", "2", "4"]), ("pixel", ["6", "12", "24"])] {
            for option in values {
                let draft = try await render(tool, option)
                let left = sample(draft.preview.thumbnail, 159, 60), right = sample(draft.preview.thumbnail, 160, 60)
                if tool == "pixel" { try check(left == right, "Pixel block across center \(option)") }
                else { try check(left != red, "\(tool) changes edge \(option)") }
            }
        }
        var jpegSizes: Set<Int> = []
        for option in ["55", "75", "90"] {
            let jpg = try await render("jpeg", option)
            jpegSizes.insert(jpg.bytes.count)
            try check(jpg.ext == "jpg" && sample(jpg.preview.thumbnail, 5, 5).min()! > 245, "White JPEG matte")
        }
        try check(jpegSizes.count == 3, "JPEG quality changes output")
        for ext in ["jpg", "png", "webp"] {
            let image = try await render("convert", ext)
            let expected = UTType(filenameExtension: ext)?.preferredFilenameExtension?.uppercased()
            try check(image.ext == ext && image.preview.format == expected, "Format \(ext)")
            try check(sample(image.preview.thumbnail, 5, 5)[3] == (ext == "jpg" ? 255 : 0), "Alpha \(ext)")
            let saved = try await renderer.save(image, stem: "Picture test")
            defer { try? FileManager.default.removeItem(at: saved) }
            try check(try Data(contentsOf: saved) == image.bytes, "Saved \(ext) matches preview")
        }
        try check(try Data(contentsOf: src) == original, "Source unchanged")
        for (index, color) in [red, green, yellow, blue, red, blue, yellow, green].enumerated() {
            let orientation = index + 1
            let rotated = root.appendingPathComponent("orientation-\(orientation).jpg")
            try fixture(rotated, type: .jpeg, orientation: orientation)
            let metadata = try await renderer.inspect(rotated)
            let png = try await renderer.render(rotated, tool: "convert", option: "png")
            let expected = orientation >= 5 ? "3:4" : "4:3"
            try check(metadata.ratio == expected && png.preview.ratio == expected, "EXIF size \(orientation)")
            try check(!metadata.hasAlpha, "JPEG has no alpha channel")
            for thumbnail in [metadata.thumbnail, png.preview.thumbnail] {
                let pixel = sample(thumbnail, 40, 40)
                try check(zip(pixel, color).allSatisfy { abs($0 - $1) < 10 }, "EXIF orientation \(orientation)")
            }
        }
        for type in [UTType.heic, .tiff, .bmp] {
            let input = root.appendingPathComponent("source.\(type.preferredFilenameExtension!)")
            try fixture(input, type: type)
            let converted = try await renderer.render(input, tool: "convert", option: "png")
            try check(converted.preview.ratio == "4:3", "Import \(type.identifier)")
        }
        let gif = root.appendingPathComponent("frames.gif")
        try fixture(gif, type: .gif)
        try check(try await renderer.inspect(gif).frames == 2, "GIF frame count")
        let first = try await renderer.render(gif, tool: "convert", option: "png")
        try check(sample(first.preview.thumbnail, 40, 40)[0] > 170 && first.preview.frames == 1, "First GIF frame")
        for option in ["15", "16385", "invalid"] {
            do {
                _ = try await renderer.render(src, tool: "resize", option: option)
                throw NSError(domain: "Invalid resize accepted", code: 1)
            } catch is QError { }
        }
        let broken = root.appendingPathComponent("broken.png")
        try Data("invalid".utf8).write(to: broken)
        do {
            _ = try await renderer.inspect(broken)
            throw NSError(domain: "Corrupt file accepted", code: 1)
        } catch is QError { }
        print("Image metadata, transforms, formats, transparency, GIF, EXIF and invalid input passed.")
        let object = root.appendingPathComponent("subject.png")
        try fixture(object, subject: true)
        let cut = try await renderer.render(object, tool: "cutout", option: "")
        let center = sample(cut.preview.thumbnail, 160, 120)[3], corner = sample(cut.preview.thumbnail, 5, 5)[3]
        try check(center > 180 && corner < 50, "Foreground mask alpha \(center), \(corner)")
        print("Vision foreground extraction passed.")
        try await metadataAndErrors(renderer, root)
        try await geometry(renderer, root)
        try await detailComparison(renderer, root)
        try await filters(renderer, root)
        try await tiles(renderer, root)
        try await encoders(renderer, root)
        try await foreground(renderer, root)
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        try check(!files.contains { $0.hasPrefix("QUANT-") }, "WebP scratch cleanup")
    }
}

private extension PictureTests {
    typealias Pixel = SIMD4<UInt8>

    /// Decode from disk at full resolution, independent of QUANT's thumbnail path.
    struct Raster {
        let width: Int
        let height: Int
        let pixels: [Pixel]
        let orientation: Int

        init(_ url: URL) throws {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw QError("Could not decode the exported image.")
            }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            try self.init(image, orientation: properties?[kCGImagePropertyOrientation] as? Int ?? 1)
        }

        init(_ image: CGImage, orientation: Int = 1) throws {
            self.orientation = orientation
            let w = image.width, h = image.height
            width = w
            height = h
            var data = [Pixel](repeating: .zero, count: w * h)
            try data.withUnsafeMutableBytes { bytes in
                guard let context = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                              bytesPerRow: w * 4, space: rgb, bitmapInfo: alpha) else {
                    throw QError("Could not allocate the verification raster.")
                }
                context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            pixels = data
        }

        subscript(_ x: Int, _ y: Int) -> Pixel { pixels[y * width + x] }
    }

    static func pattern(_ url: URL, _ width: Int, _ height: Int, color: (Int, Int) -> Pixel) throws {
        var pixels = [Pixel](repeating: .zero, count: width * height)
        for y in 0..<height {
            for x in 0..<width { pixels[y * width + x] = color(x, y) }
        }
        let bytes = pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: rgb, bitmapInfo: .init(rawValue: CGImageAlphaInfo.last.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw QError("Could not create the color pattern.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        try check(CGImageDestinationFinalize(destination), "Write color pattern")
    }

    static func exported(_ renderer: PictureRenderer, _ source: URL, _ id: String, _ option: String) async throws -> Raster {
        let draft = try await renderer.render(source, tool: id, option: option)
        let file = try await renderer.save(draft, stem: "Fixture \(id)")
        defer { try? FileManager.default.removeItem(at: file) }
        let raster = try Raster(file)
        try check(raster.width == draft.preview.width && raster.height == draft.preview.height
                  && raster.orientation == 1, "\(id) saved dimensions and normalized orientation")
        try check(try Data(contentsOf: file) == draft.bytes, "\(id) saved preview data")
        return raster
    }

    static func geometry(_ renderer: PictureRenderer, _ root: URL) async throws {
        let source = root.appendingPathComponent("asymmetric.png")
        try pattern(source, 19, 12) { x, y in Pixel(UInt8(x * 12), UInt8(y * 20), 125, 255) }
        let original = try Raster(source)
        let w = original.width, h = original.height
        for key in ["left", "right", "half", "mirror"] {
            let turn = try await exported(renderer, source, "rotate", key)
            let swap = key == "left" || key == "right"
            try check(turn.width == (swap ? h : w) && turn.height == (swap ? w : h), "Rotated extent")
            for y in 0..<h {
                for x in 0..<w {
                    let mapped: Pixel
                    switch key {
                    case "left": mapped = turn[y, w - 1 - x]
                    case "right": mapped = turn[h - 1 - y, x]
                    case "half": mapped = turn[w - 1 - x, h - 1 - y]
                    default: mapped = turn[w - 1 - x, y]
                    }
                    try check(mapped == original[x, y], "Rotation \(key) pixel \(x), \(y)")
                }
            }
        }
        let exif = root.appendingPathComponent("manual-after-exif.jpg")
        try fixture(exif, type: .jpeg, orientation: 6)
        let restored = try await exported(renderer, exif, "rotate", "left")
        try check(restored.width == 320 && restored.height == 240 && restored[40, 40].x > 175
                  && restored[40, 180].z > 175, "EXIF orientation before manual rotation")
        print("rotate: all pixels of four transforms, EXIF plus manual rotation and saved orientation passed.")
        for (key, width, height, dx, dy) in [("square", 12, 12, 3, 0), ("wide", 19, 10, 0, 1),
                                             ("tall", 6, 12, 6, 0), ("post", 9, 12, 5, 0)] {
            let crop = try await exported(renderer, source, "crop", key)
            try check(crop.width == width && crop.height == height, "Crop size \(key)")
            for y in 0..<height {
                for x in 0..<width {
                    try check(crop[x, y] == original[x + dx, y + dy], "Crop offset \(key)")
                }
            }
        }
        let portrait = root.appendingPathComponent("portrait.png")
        try pattern(portrait, 11, 24) { _, y in Pixel(10, UInt8(y * 10), 80, 255) }
        let square = try await exported(renderer, portrait, "crop", "square")
        try check(square.width == 11 && square.height == 11 && square[0, 0].y == 60
                  && square[10, 10].y == 160, "Odd vertical crop bias")
        print("crop: all four ratios, odd margins and exact source coordinates passed.")
        let panorama = root.appendingPathComponent("panorama.png")
        try pattern(panorama, 33_000, 16) { x, _ in x < 16_500 ? Pixel(220, 30, 40, 255) : Pixel(0, 90, 160, 255) }
        let largest = try await exported(renderer, panorama, "resize", "16384")
        try check(largest.width == 16_384 && largest.height == 8 && largest[4, 3].x > 200
                  && largest[16_380, 3].z > 145, "Panorama maximum edge and colors")
        let narrow = try await exported(renderer, panorama, "resize", "16")
        try check(narrow.width == 16 && narrow.height == 1 && narrow[1, 0].x > 190 && narrow[14, 0].z > 130,
                  "Minimum height of one pixel")
        let tiny = root.appendingPathComponent("single.png")
        try pattern(tiny, 1, 1) { _, _ in Pixel(45, 70, 190, 255) }
        for (id, option) in [("resize", "16384"), ("crop", "wide"), ("crop", "tall"), ("rotate", "left")] {
            let single = try await exported(renderer, tiny, id, option)
            try check(single.pixels == [Pixel(45, 70, 190, 255)], "One-pixel \(id)")
        }
        print("resize: 33,000 px panorama to both size limits, 1 px output and no enlargement passed.")
    }

    static func detailComparison(_ renderer: PictureRenderer, _ root: URL) async throws {
        let patternURL = root.appendingPathComponent("fine-color.png")
        try pattern(patternURL, 1200, 800) { x, y in
            let grain = UInt8(truncatingIfNeeded: x * 79 + y * 31 + (x * y) % 89)
            return Pixel(grain, UInt8(truncatingIfNeeded: y), UInt8(truncatingIfNeeded: x), 255)
        }
        let jpeg = root.appendingPathComponent("fine-color.jpg")
        guard let source = CGImageSourceCreateWithURL(patternURL as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let chart = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                    bytesPerRow: 0, space: rgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let dest = CGImageDestinationCreateWithURL(jpeg as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw QError("Could not make a color chart.") }
        chart.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let tags: [CFString: Any] = [kCGImagePropertyOrientation: 6, kCGImageDestinationLossyCompressionQuality: 0.94]
        CGImageDestinationAddImage(dest, chart.makeImage()!, tags as CFDictionary)
        try check(CGImageDestinationFinalize(dest), "Save JPEG chart")
        let raw = try Raster(jpeg)
        try check(raw.orientation == 6, "Fixture has EXIF rotation")
        let upright = try await exported(renderer, jpeg, "convert", "png")
        try check(upright.width == raw.height && upright.height == raw.width, "Portrait chart orientation")
        for y in 0..<raw.height {
            for x in 0..<raw.width {
                try check(raw[x, y] == upright[raw.height - y - 1, x], "Lossless copy of decoded JPEG colors")
            }
        }
        let input = try await renderer.inspect(jpeg)
        let draft = try await renderer.render(jpeg, tool: "jpeg", option: "55")
        try check(draft.sizeChange(from: input)?.contains("smaller") == true, "Compression savings label")
        let saved = try await renderer.save(draft, stem: "Quality")
        defer { try? FileManager.default.removeItem(at: saved) }
        let artifact = try Raster(saved)
        let bigger = try await renderer.render(saved, tool: "jpeg", option: "90")
        try check(bigger.sizeChange(from: draft.preview)?.contains("larger") == true, "Recompression growth label")
        for (focus, left, top) in [(CGPoint.zero, 0, 0), (CGPoint(x: 0.5, y: 0.5), 304, 536),
                                   (CGPoint(x: 0.25, y: 0.75), 104, 836), (CGPoint(x: 1, y: 1), 608, 1072)] {
            let detail = try await renderer.detail(jpeg, draft: draft, focus: focus)
            let original = try Raster(detail.original), preview = try Raster(detail.preview)
            try check(original.width == 192 && original.height == 128 && preview.width == 192 && preview.height == 128,
                      "Matched detail rectangles")
            for y in 0..<128 {
                for x in 0..<192 {
                    try check(original[x, y] == upright[left + x, top + y] && preview[x, y] == artifact[left + x, top + y],
                              "Full-resolution pixels of original and saved JPEG")
                }
            }
        }
        try await rejected("Different image dimensions") {
            _ = try await renderer.detail(patternURL, draft: draft, focus: .zero)
        }
        // Simulate another editor replacing the selected photo with one of identical display dimensions.
        try Data(contentsOf: saved).write(to: jpeg, options: .atomic)
        try await rejected("Changed file used for detail") {
            _ = try await renderer.detail(jpeg, draft: draft, focus: .zero)
        }
        try await rejected("Changed file used for another setting") {
            _ = try await renderer.render(jpeg, tool: "jpeg", option: "75", matching: input.revision)
        }
        let fresh = try await renderer.inspect(jpeg)
        let recovered = try await renderer.render(jpeg, tool: "jpeg", option: "75", matching: fresh.revision)
        try check(recovered.preview.dimensions == input.dimensions && recovered.source != draft.source,
                  "Reselecting the replacement photo restores editing")
        print("detail: EXIF source, four crop positions, encoded JPEG, size comparison and replacement recovery passed.")
    }

    static func filters(_ renderer: PictureRenderer, _ root: URL) async throws {
        let step = root.appendingPathComponent("edge.png")
        try pattern(step, 160, 100) { x, _ in
            let value: UInt8 = x < 80 ? 80 : 170
            return Pixel(value, value, value, 255)
        }
        var previousBlur = 90, previousSharp = 90
        for (blur, sharp) in [("2", "1"), ("5", "2"), ("10", "4")] {
            let soft = try await exported(renderer, step, "blur", blur)
            let enhanced = try await exported(renderer, step, "sharpen", sharp)
            let softGap = Int(soft[80, 50].x) - Int(soft[79, 50].x)
            let sharpGap = Int(enhanced[80, 50].x) - Int(enhanced[79, 50].x)
            try check(softGap > 0 && softGap < previousBlur, "Blur \(blur) decreases edge contrast")
            try check(sharpGap > previousSharp, "Sharpen \(sharp) increases edge contrast")
            for raster in [soft, enhanced] {
                try check(raster[0, 0] == Pixel(80, 80, 80, 255) && raster[159, 99] == Pixel(170, 170, 170, 255),
                          "Solid corners stay opaque and unchanged")
            }
            print("blur \(blur) / sharpen \(sharp): edge contrast 90 → \(softGap) / \(sharpGap).")
            previousBlur = softGap
            previousSharp = sharpGap
        }
        let source = root.appendingPathComponent("translucent.png")
        try pattern(source, 80, 40) { x, _ in
            if x < 20 { return Pixel(10, 220, 70, 0) }
            return Pixel(90, 130, 220, x < 60 ? 128 : 255)
        }
        let original = try Raster(source)
        let gray = try await exported(renderer, source, "effects", "gray")
        let invert = try await exported(renderer, source, "effects", "negative")
        let warm = try await exported(renderer, source, "effects", "warm")
        for x in [5, 35, 75] {
            let p = original[x, 20], g = gray[x, 20], neg = invert[x, 20], hue = warm[x, 20]
            try check(g.x == g.y && g.x == g.z && g.w == p.w && neg.w == p.w && hue.w == p.w, "Filter alpha")
            for c in 0..<3 {
                try check(abs(Int(neg[c]) + Int(p[c]) - Int(p.w)) <= 1, "Negative channel \(c)")
            }
        }
        try check(warm[75, 20].x > 90 && warm[75, 20].z < 220 && warm[75, 20].z > 185, "Warm blue patch")
        let patches = root.appendingPathComponent("neutral.png")
        let colors = [Pixel(0, 0, 0, 255), Pixel(130, 130, 130, 255), Pixel(204, 157, 126, 255), Pixel(repeating: 255)]
        try pattern(patches, 80, 16) { x, _ in colors[x / 20] }
        let tinted = try await exported(renderer, patches, "effects", "warm")
        let neutral = tinted[25, 8], beige = tinted[45, 8]
        try check(neutral.x > neutral.y && neutral.y > neutral.z && neutral.x - neutral.z > 8, "Warm neutral grays")
        try check(beige.x > 204 && beige.x < 240 && beige.z < 126, "Warm skin-tone patch without clipping")
        try check(tinted[5, 8] == colors[0] && tinted[65, 8].z > 225, "Warm shadow and highlight balance")
        print("effects: gray, invert and warm RGB channels at three alpha levels passed.")
        for size in [8, 16, 32] {
            let frame = try await exported(renderer, source, "border", String(size))
            for y in 0..<frame.height {
                for x in 0..<frame.width {
                    var expected = Pixel(repeating: 255)
                    if (size..<(size + 80)).contains(x) && (size..<(size + 40)).contains(y) {
                        let p = original[x - size, y - size]
                        for c in 0..<3 { expected[c] = 255 - p.w + p[c] }
                    }
                    try check(frame[x, y] == expected, "Border \(size) and matte pixel \(x), \(y)")
                }
            }
        }
        print("border: all four sides and white composites for three widths passed.")
        let strip = root.appendingPathComponent("strip.png")
        try pattern(strip, 384, 128) { x, _ in
            (128..<256).contains(x) ? Pixel(20, 70, 190, 128) : Pixel(240, 0, 0, 255)
        }
        let avatar = try await exported(renderer, strip, "avatar", "128")
        let opaque = avatar.pixels.filter { $0.w == 128 }.count
        let softened = avatar.pixels.filter { $0.w > 0 && $0.w < 128 }.count
        try check((12_300...13_000).contains(opaque) && softened > 100 && avatar[64, 64].z > 90,
                  "Circular center crop and antialiasing")
        try check(avatar.pixels.allSatisfy { $0.x <= 11 && $0.w <= 128 }, "Avatar crop excludes both outer strips")
        print("avatar: antialiasing, source alpha, centered crop and transparent corners passed.")
    }

    static func tiles(_ renderer: PictureRenderer, _ root: URL) async throws {
        let grid = root.appendingPathComponent("tiles.png")
        try pattern(grid, 53, 37) { x, y in Pixel(UInt8(4*x), UInt8(6*y), 80, 255) }
        for block in [6, 12, 24] {
            let frame = try await exported(renderer, grid, "pixel", String(block))
            for y in 0..<frame.height {
                let top = (y / block) * block
                let green = UInt8(3 * (top + min(top + block, frame.height) - 1))
                for x in 0..<frame.width {
                    let left = (x / block) * block
                    let red = UInt8(2 * (left + min(left + block, frame.width) - 1))
                    try check(frame[x, y] == Pixel(red, green, 80, 255), "Mean of tile \(block) at \(x), \(y)")
                }
            }
        }
        let line = root.appendingPathComponent("line.png")
        try pattern(line, 16_385, 1) { x, _ in Pixel(x % 2 == 0 ? 0 : 255, 0, 0, 255) }
        let frame = try await exported(renderer, line, "pixel", "6")
        try check(frame.pixels.allSatisfy { $0.w == 255 } && frame[8192, 0].x == 128 && frame[16_384, 0].x == 102,
                  "Opaque single-row mosaic and partial last tile")
        let small = root.appendingPathComponent("small.png")
        try pattern(small, 2, 2) { x, y in x == y ? Pixel(240, 40, 100, 255) : Pixel(0, 220, 0, 0) }
        let average = try await exported(renderer, small, "pixel", "24")
        try check(average.pixels.allSatisfy { $0 == Pixel(120, 20, 50, 128) }, "Premultiplied block mean")
        print("pixel: every tile for 6/12/24 px, partial edges, 2×2 alpha and a 16,385×1 row passed.")
    }

    static func encoders(_ renderer: PictureRenderer, _ root: URL) async throws {
        let noise = root.appendingPathComponent("texture.png")
        try pattern(noise, 192, 128) { x, y in
            let sample = UInt8((x * 73 + y * 131 + x * y * 17 % 251) % 256)
            return Pixel(sample, sample, sample, 255)
        }
        let texture = try Raster(noise)
        var previousSize = 0, previousError = Int.max
        for quality in ["55", "75", "90"] {
            let output = try await renderer.render(noise, tool: "jpeg", option: quality)
            let file = try await renderer.save(output, stem: "Texture")
            defer { try? FileManager.default.removeItem(at: file) }
            let artifact = try Raster(file)
            try check(artifact.pixels.count == texture.pixels.count, "JPEG pixel count")
            var error = 0
            for (p, q) in zip(artifact.pixels, texture.pixels) {
                let delta = Int(p.x) - Int(q.x)
                error += delta * delta
            }
            try check(output.bytes.count > previousSize && error < previousError, "JPEG quality orders size and distortion")
            print("jpeg \(quality)%: \(output.bytes.count) bytes, mean squared error \(error / artifact.pixels.count).")
            previousSize = output.bytes.count
            previousError = error
        }
        let translucent = root.appendingPathComponent("translucent.png")
        try pattern(translucent, 80, 40) { _, _ in Pixel(90, 130, 220, 128) }
        let matte = try await exported(renderer, translucent, "jpeg", "90")
        let p = matte[35, 20]
        try check(abs(Int(p.x) - 172) < 5 && abs(Int(p.y) - 192) < 5 && abs(Int(p.z) - 237) < 5 && p.w == 255,
                  "JPEG partially transparent source over white")
        let wide = root.appendingPathComponent("webp-edge.png")
        try pattern(wide, 16_384, 1) { x, _ in x < 8192 ? Pixel(12, 30, 190, 255) : Pixel(200, 80, 150, 128) }
        let draft = try await renderer.render(wide, tool: "convert", option: "webp")
        try check(draft.bytes.starts(with: Data("RIFF".utf8)) && draft.bytes[8..<12] == Data("WEBP".utf8),
                  "WebP signature")
        let saved = try await renderer.save(draft, stem: "Maximum WebP")
        defer { try? FileManager.default.removeItem(at: saved) }
        let details = try await renderer.inspect(saved)
        try check(details.format == "WEBP" && details.byteCount == draft.bytes.count && details.ratio == "16384:1",
                  "WebP size and metadata at the maximum dimension")
        let restored = try await exported(renderer, saved, "convert", "png")
        try check(restored.pixels == (try Raster(wide)).pixels, "16,384 px WebP round-trip")
        print("convert: JPEG/PNG/WebP saved data and all 16,384 WebP pixels after reimport passed.")
        let maximum = root.appendingPathComponent("maximum.png")
        try pattern(maximum, 65_535, 1) { _, _ in Pixel(60, 120, 180, 255) }
        let jpeg = try await exported(renderer, maximum, "jpeg", "75")
        try check(jpeg.width == 65_535 && jpeg.height == 1 && jpeg[32_767, 0].z > 170, "JPEG maximum width")
        let oversized = root.appendingPathComponent("oversized.png")
        try pattern(oversized, 65_536, 1) { _, _ in Pixel(60, 120, 180, 255) }
        for (tool, option) in [("convert", "webp"), ("convert", "jpg"), ("jpeg", "75")] {
            try await rejected("Oversized \(tool) \(option)") {
                _ = try await renderer.render(oversized, tool: tool, option: option)
            }
        }
    }

    static func rejected(_ reason: String, _ operation: () async throws -> Void) async throws {
        do { try await operation() }
        catch is QError { return }
        throw QError("Picture test failed — \(reason) was accepted.")
    }

    static func metadataAndErrors(_ renderer: PictureRenderer, _ root: URL) async throws {
        let source = root.appendingPathComponent("large.png")
        try pattern(source, 1200, 800) { x, y in Pixel(UInt8(x % 256), UInt8(y % 256), 80, 255) }
        let info = try await renderer.inspect(source)
        let details = Dictionary(uniqueKeysWithValues: info.details.map { ($0.name, $0.value) })
        try check(info.width == 1200 && info.height == 800 && info.thumbnail.width == 900 && info.thumbnail.height == 600,
                  "Original dimensions are independent of thumbnail size")
        try check(info.depth == 8 && info.format == "PNG" && info.ratio == "3:2" && info.frames == 1
                  && info.color != "Unknown" && details["Megapixels"] == String(format: "%.2f MP", 0.96),
                  "Image metadata and displayed megapixels")
        let gray = root.appendingPathComponent("gray-16.png")
        let ramp = (0..<256).map { UInt16($0 * 257) }
        let encoded = ramp.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: encoded as CFData),
              let image = CGImage(width: 256, height: 1, bitsPerComponent: 16, bitsPerPixel: 16,
                                  bytesPerRow: 512, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: .byteOrder16Little, provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent),
              let writer = CGImageDestinationCreateWithURL(gray as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw QError("Could not prepare the 16-bit fixture.") }
        CGImageDestinationAddImage(writer, image, nil)
        try check(CGImageDestinationFinalize(writer), "Write 16-bit image")
        let highDepth = try await renderer.inspect(gray)
        try check(highDepth.depth == 16 && !highDepth.hasAlpha, "16-bit grayscale metadata")
        let srgb = try await renderer.render(gray, tool: "convert", option: "png")
        try check(srgb.preview.depth == 8 && sample(srgb.preview.thumbnail, 255, 0)[0] > 250,
                  "16-bit source exports an 8-bit copy")
        for (type, suffix) in [(UTType.jpeg, "jpg"), (.png, "png")] {
            let file = root.appendingPathComponent("complete.\(suffix)")
            try fixture(file, type: type)
            let data = try Data(contentsOf: file)
            for fraction in [50, 99] {
                let broken = root.appendingPathComponent("cut-\(fraction).\(suffix)")
                try data.prefix(data.count * fraction / 100).write(to: broken)
                try await rejected("Truncated \(suffix) inspection") { _ = try await renderer.inspect(broken) }
                try await rejected("Truncated \(suffix) export") {
                    _ = try await renderer.render(broken, tool: "convert", option: "png")
                }
            }
            try (data + Data("extra data".utf8)).write(to: file)
            try check(try await renderer.inspect(file).width == 320, "Valid \(suffix) with trailing data")
            if type == .jpeg {
                // Add a complete JPEG inside a metadata segment, then truncate only the main image.
                let length = data.count + 2
                try check(length <= 65_535, "Embedded fixture size")
                let header = Data([0xff, 0xe2, UInt8(length >> 8), UInt8(truncatingIfNeeded: length)])
                var embedded = data
                embedded.insert(contentsOf: header + data, at: 2)
                try (embedded + Data([0xff, 0xda])).write(to: file)
                try check(try await renderer.inspect(file).height == 240, "JPEG thumbnail and extra trailer")
                try embedded.dropLast(300).write(to: file)
                try await rejected("Thumbnail without complete main JPEG") {
                    _ = try await renderer.render(file, tool: "rotate", option: "left")
                }
            }
        }
        try await rejected("Directory") { _ = try await renderer.inspect(root) }
        for id in ["rotate", "convert", "resize", "crop", "effects", "blur", "jpeg", "pixel", "sharpen", "avatar", "border"] {
            try await rejected("Invalid \(id) option") { _ = try await renderer.render(source, tool: id, option: "unknown") }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await renderer.render(source, tool: "rotate", option: "right")
        }
        do {
            _ = try await cancelled.value
            throw QError("A cancelled image job completed.")
        } catch is CancellationError { }
        print("imageinfo: full-size metadata, 900 px preview, truncated PNG/JPEG, invalid choices and cancellation passed.")
    }

    static func foreground(_ renderer: PictureRenderer, _ root: URL) async throws {
        let photo = root.appendingPathComponent("asymmetric-subject.png")
        try pattern(photo, 320, 240) { x, y in
            let d = (x - 92) * (x - 92) + (y - 74) * (y - 74)
            return d < 3600 ? Pixel(24, 80, 190, d < 36 ? 130 : 255) : Pixel(repeating: 255)
        }
        let image = try await exported(renderer, photo, "cutout", "")
        try check(image[92, 74].w > 95 && image[92, 74].w <= 130, "Foreground preserves partial source alpha")
        try check(image[112, 74].w > 190 && image[112, 74].z > 140, "Foreground color and opacity")
        try check(image[92, 165].w < 40 && image[227, 74].w < 40 && image[319, 239].w < 40,
                  "Asymmetric mask alignment")
        let blank = root.appendingPathComponent("blank.png")
        try pattern(blank, 320, 240) { _, _ in Pixel(repeating: 255) }
        try await rejected("Uniform background without a subject") {
            _ = try await renderer.render(blank, tool: "cutout", option: "")
        }
        print("cutout: Vision foreground alignment, partial alpha, clear background and no-subject error passed.")
    }
}
