// Build with Shared.swift and Colors.swift. The sole argument is an existing scratch directory.
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@main enum QColorsTests {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw QError("Pass a scratch directory.") }
        let started = ContinuousClock.now
        let scratch = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent("Color fixtures \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let url = scratch.appendingPathComponent("color fixture.png")

        conversions()
        contrast()
        shades()
        gradients()
        gradientPixels()
        viewport()
        try await pixels(url)
        try await displayPixels(url)
        try await palette(url)
        try await profilesAndDamage(url)
        try await exports(scratch)
        print("All six color tools passed in \(ContinuousClock.now - started).")
    }

    private static func conversions() {
        let color = QColorRGB(136, 204, 255)
        for text in ["#88ccff", " 88CCFF\n", "#8Cf", "rgb(136, 204, 255)", "136,204,255", "RGB(136 204 255)"] {
            precondition(QColorRGB(text) == color)
        }
        precondition(color.hex == "#88CCFF" && color.rgb == "rgb(136, 204, 255)")
        precondition(QColorRGB("255,0,9")?.hex == "#FF0009")
        precondition(QColorRGB(color.color) == color)
        for text in ["#", "##fff", "#0000", "nope", "rgb(3,,5)", "256,0,0", "-1,1,1", "1.5,0,1", "1,2,3,4",
                     "rgb(3 4 5", "1,2,3)", "#１２３", "1,2,3\0", "rgb(1 2,3)", "rgb(4%, 0, 0)",
                     String(repeating: " ", count: 512) + "#abcdef"] {
            precondition(QColorRGB(text) == nil)
        }
        for n in 0..<4096 {
            let value = QColorRGB(UInt8(n >> 8) * 17, UInt8(n >> 4 & 15) * 17, UInt8(n & 15) * 17)
            precondition(QColorRGB(String(format: "#%03X", n)) == value)
            precondition(QColorRGB(value.hex) == value && QColorRGB(value.rgb) == value)
        }
        for n in UInt8.min...UInt8.max {
            let value = QColorRGB(n, 255 - n, n ^ 0x55)
            precondition(QColorRGB(value.color) == value)
        }
        print("color: 4,096 HEX shorthand and RGB round trips, 256 picker values, malformed inputs.")
    }

    private static func contrast() {
        let color = QColorRGB(136, 204, 255)
        let white = QColorRGB(255, 255, 255), black = QColorRGB(0, 0, 0)
        precondition(white.contrast(with: black) == 21 && black.contrast(with: white) == 21)
        precondition(color.contrast(with: color) == 1)
        precondition(white.contrast(with: QColorRGB(118, 118, 118)) >= 4.5)
        precondition(white.contrast(with: QColorRGB(119, 119, 119)) < 4.5)
        precondition(abs(QColorRGB(10, 10, 10).luminance - 0.003035269835488375) < 1e-12)
        precondition(abs(QColorRGB(11, 11, 11).luminance - 0.0033465357638991604) < 1e-12)
        let pair = QColorContrast(QColorRGB(187, 35, 147), QColorRGB(8, 86, 127))
        precondition(abs(pair.ratio - 1.425539722632127) < 1e-12 && pair.formatted == "1.43 : 1")
        for (text, expected, threshold) in [("#0099FF", 2.99978868018584, 3.0),
                                            ("#006FFB", 4.499888087779618, 4.5),
                                            ("#003CF8", 6.995789329018831, 7.0)] {
            let value = QColorContrast(QColorRGB(text)!, white)
            precondition(abs(value.ratio - expected) < 1e-12 && !value.passes(threshold))
            let displayed = Double(value.formatted.split(separator: " ")[0])!
            precondition(displayed < threshold && abs(displayed - expected) < 0.0001)
        }
        precondition(QColorContrast(QColorRGB(118, 118, 118), white).passes(4.5))
        print("contrast: sRGB transfer curve, ratio symmetry, labels and decisions near 3, 4.5 and 7.")
    }

    private static func shades() {
        let color = QColorRGB(11, 50, 207)
        let shades = color.shades
        precondition(shades.count == 11 && shades[5] == color)
        for i in 1..<shades.count { precondition(shades[i - 1].luminance > shades[i].luminance) }
        precondition(shades.map(\.hex) == ["#D6DCF7", "#ADBAEF", "#8598E7", "#5C76DF", "#3354D7",
                                           "#0B32CF", "#0929AC", "#07218A", "#051967", "#031045", "#010822"])
        // Compare all channel values against the original single-precision blend.
        for n in UInt8.min...UInt8.max {
            let result = QColorRGB(n, n, n).shades
            for step in -5...5 {
                let target: Float = step < 0 ? 255 : 0
                let expected = UInt8(Float(n) + (target - Float(n)) * Float(abs(step)) / 6)
                precondition(result[step + 5] == QColorRGB(expected, expected, expected))
            }
        }
        print("shades: 11 fixed colors and 2,816 original channel blends, including black and white.")
    }

    private static func gradients() {
        let size = CGSize(width: 600, height: 200)
        for (angle, x, y) in [(0.0, 0.5, 0.0), (90, 1, 0.5), (180, 0.5, 1), (270, 0, 0.5), (360, 0.5, 0)] {
            let line = QColorRGB.endpoints(angle: angle, size: size)
            precondition(abs(line.end.x - x) < 1e-8 && abs(line.end.y - y) < 1e-8)
            precondition(abs(line.start.x + x - 1) < 1e-8 && abs(line.start.y + y - 1) < 1e-8)
        }
        let diagonal = QColorRGB.endpoints(angle: 45, size: size)
        precondition(abs(diagonal.end.x - 5.0 / 6) < 1e-8 && abs(diagonal.end.y + 0.5) < 1e-8)
        // Opposite corners must project to the two stops for any CSS angle.
        for box in [size, CGSize(width: 173, height: 563), CGSize(width: 271, height: 271)] {
            for degree in 0...360 {
                let line = QColorRGB.endpoints(angle: Double(degree), size: box)
                let x = line.start.x * box.width, y = line.start.y * box.height
                let dx = line.end.x * box.width - x, dy = line.end.y * box.height - y
                let heading = atan2(dx, -dy)
                precondition(abs(cos(heading - Double(degree) * .pi / 180) - 1) < 1e-10)
                let corners = [CGPoint.zero, CGPoint(x: box.width, y: 0), CGPoint(x: 0, y: box.height),
                               CGPoint(x: box.width, y: box.height)]
                let t = corners.map { (($0.x - x) * dx + ($0.y - y) * dy) / (dx * dx + dy * dy) }
                precondition(abs(t.min()!) < 1e-9 && abs(t.max()! - 1) < 1e-9)
            }
        }
        print("gradient: 1,083 angle and corner projections in landscape, portrait and square previews.")
    }

    private static func viewport() {
        let image = CGSize(width: 4000, height: 2000), box = CGSize(width: 600, height: 260)
        let fit = QColorViewport(image: image, canvas: box, zoom: nil, center: nil)
        precondition(fit.frame == CGRect(x: 40, y: 0, width: 520, height: 260))
        precondition(fit.pixel(at: CGPoint(x: 39, y: 96)) == nil)
        precondition(fit.pixel(at: .init(x: 40, y: 0))?.x == 0)
        precondition(fit.pixel(at: .init(x: 559.99, y: 259.99))?.y == 1999)
        for factor in [0.2, 1.3, 5.4, 17.0, 48, 150] {
            let view = QColorViewport(image: image, canvas: box, zoom: factor, center: CGPoint(x: 3121.5, y: 801.5))
            precondition(view.scale <= 48 && view.scale >= view.fit)
            let result = view.pixel(at: view.position(x: 3121, y: 801))
            precondition(result?.x == 3121 && result?.y == 801)
            let moved = view.panned(by: CGSize(width: 200_000, height: 200_000))
            let edge = QColorViewport(image: image, canvas: box, zoom: factor, center: moved)
            precondition(edge.crop.origin == .zero && edge.pixel(at: .zero)?.x == 0)
        }
    }

    @MainActor private static func raster<V: View>(_ view: V, size: CGSize, display: CGFloat) -> CGContext {
        let w = Int(size.width * display), h = Int(size.height * display)
        let flags = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue).union(.byteOrder32Big)
        let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: flags.rawValue)!
        let content = view.frame(width: size.width, height: size.height).environment(\.displayScale, display)
        let renderer = ImageRenderer(content: content)
        renderer.scale = display
        renderer.render(rasterizationScale: display) { _, draw in
            context.scaleBy(x: display, y: display)
            draw(context)
        }
        return context
    }

    @MainActor private static func gradientPixels() {
        let start = QColorRGB(255, 0, 51), end = QColorRGB(0, 204, 255)
        let size = CGSize(width: 100, height: 30)
        for angle in [0.0, 45, 90, 270] {
            let view = QColorGradientPreview(start: start, end: end, angle: angle)
            let context = raster(view, size: size, display: 2)
            let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
            for y in [5, 29, 55] {
                for x in [5, 49, 99, 137, 191] {
                    // CSS interpolates the two HEX stops directly in sRGB.
                    let u = Double(x) + 0.5, v = Double(context.height - y) - 0.5
                    let t: Double
                    switch angle {
                    case 0: t = v / Double(context.height)
                    case 45: t = (u + v) / Double(context.width + context.height)
                    case 90: t = u / Double(context.width)
                    default: t = 1 - u / Double(context.width)
                    }
                    let index = y * context.bytesPerRow + x * 4
                    for (channel, value) in [255 * (1 - t), 204 * t, 51 + 204 * t].enumerated() {
                        precondition(abs(Double(bytes[index + channel]) - value) < 2)
                    }
                }
            }
        }
        print("gradient: rendered sRGB interpolation at four CSS angles.")
    }

    @MainActor private static func displayPixels(_ url: URL) async throws {
        // A one-pixel checkerboard makes both interpolation and half-pixel offsets visible.
        var data = [UInt8]()
        for y in 0..<84 {
            for x in 0..<100 {
                data += [UInt8(x % 2 * 255), UInt8(y % 2 * 255), UInt8((x * 7 + y) % 256), 255]
            }
        }
        let canvas = CGSize(width: 32, height: 28)
        for orientation in 1...8 {
            try write(data, width: 100, orientation: orientation, to: url)
            let photo = try await QColorPhoto.read(url, paletteOnly: false)
            let size = CGSize(width: photo.width, height: photo.height)
            for display: CGFloat in [1, 2] {
                for factor: CGFloat in [1, 1.25, 1.26, 1.5, 2] {
                    // Pan to the far corner at a fractional zoom that puts
                    // the outermost pixels directly on a rounding boundary.
                    let center = factor == 1.5 ? CGPoint(x: size.width, y: size.height) : CGPoint(x: 40.5, y: 41.5)
                    let view = QColorViewport(image: size, canvas: canvas, zoom: factor / display,
                                              center: center, displayScale: display)
                    precondition(view.actualSize * display == 1 && view.physicalScale == factor)
                    let tile = QColorImageTile(image: photo.crop(view.crop)!, orientation: photo.orientation, viewport: view)
                    let context = raster(tile, size: canvas, display: display)
                    let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
                    for y in 0..<context.height {
                        for x in 0..<context.width {
                            let point = CGPoint(x: CGFloat(x) / display, y: CGFloat(y) / display)
                            let hit = view.pixel(at: point)!
                            let rgb = photo.sample(x: hit.x, y: hit.y)!.rgb
                            let i = y * context.bytesPerRow + 4 * x
                            precondition(pixels[i + 3] == 255 && rgb == QColorRGB(pixels[i], pixels[i + 1], pixels[i + 2]))
                        }
                    }
                }
            }
        }
        print("finder: rendered pixels match selection for EXIF 1–8, five zoom levels and 1×/2× displays.")
    }

    private static func write(_ bytes: [UInt8], width: Int, orientation: Int = 1, type: UTType = .png,
                              space: CFString = CGColorSpace.sRGB, to url: URL) throws {
        let image = CGImage(width: width, height: bytes.count / (4 * width), bitsPerComponent: 8,
                            bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpace(name: space)!,
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue).union(.byteOrder32Big),
                            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
                            shouldInterpolate: false, intent: .defaultIntent)!
        let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw QError("Could not write fixture.") }
    }

    private static func readCrop(_ image: CGImage) -> QColorRGB {
        let flags = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue).union(.byteOrder32Big)
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: flags.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        return QColorRGB(bytes[0], bytes[1], bytes[2])
    }

    private static func pixels(_ url: URL) async throws {
        let data: [UInt8] = [255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255,
                             255, 255, 255, 255, 1, 2, 3, 128, 17, 18, 19, 0]
        let ordering = [[0, 1, 2, 3, 4, 5], [2, 1, 0, 5, 4, 3], [5, 4, 3, 2, 1, 0], [3, 4, 5, 0, 1, 2],
                        [0, 3, 1, 4, 2, 5], [3, 0, 4, 1, 5, 2], [5, 2, 4, 1, 3, 0], [2, 5, 1, 4, 0, 3]]
        for orientation in 1...8 {
            try write(data, width: 3, orientation: orientation, to: url)
            let photo = try await QColorPhoto.read(url, paletteOnly: false)
            precondition(photo.width == (orientation < 5 ? 3 : 2) && photo.width * photo.height == 6)
            precondition(photo.sample(x: -1, y: 0) == nil && photo.sample(x: 0, y: photo.height) == nil)
            precondition(photo.crop(CGRect(x: 3, y: 3, width: 2, height: 1)) == nil)
            let view = QColorViewport(image: CGSize(width: photo.width, height: photo.height),
                                      canvas: CGSize(width: 501, height: 257), zoom: nil, center: nil)
            for (position, id) in ordering[orientation - 1].enumerated() {
                let x = position % photo.width, y = position / photo.width, index = id * 4
                let hit = view.pixel(at: view.position(x: x, y: y))
                precondition(hit?.x == x && hit?.y == y)
                let sample = photo.sample(x: x, y: y)!
                precondition(sample.rgb == QColorRGB(data[index], data[index + 1], data[index + 2]))
                precondition(sample.alpha == data[index + 3])
                let crop = photo.crop(CGRect(x: x, y: y, width: 1, height: 1))
                precondition(crop?.width == 1 && crop?.height == 1)
                if sample.alpha == 255 { precondition(readCrop(crop!) == sample.rgb) }
            }
        }
        try write([31, 63, 95, 1, 31, 63, 95, 254, 31, 63, 95, 128], width: 3, to: url)
        let photo = try await QColorPhoto.read(url, paletteOnly: false)
        precondition(photo.sample(x: 0, y: 0)?.hexa == "#1F3F5F01" && photo.sample(x: 0, y: 0)?.opacity == "0.4%")
        precondition(photo.sample(x: 1, y: 0)?.hexa == "#1F3F5FFE" && photo.sample(x: 1, y: 0)?.opacity == "99.6%")
        precondition(photo.sample(x: 2, y: 0)?.hexa == "#1F3F5F80" && photo.sample(x: 2, y: 0)?.opacity == "50.2%")
        print("finder: EXIF 1–8, actual cropped pixel values, invisible RGB, alpha extremes and coordinate mapping.")
    }

    private static func palette(_ url: URL) async throws {
        try write([255, 0, 0, 255, 255, 0, 0, 255, 0, 0, 255, 255,
                   0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0], width: 3, orientation: 6, to: url)
        let photo = try await QColorPhoto.read(url, paletteOnly: true)
        precondition(photo.palette == [QColorRGB(255, 0, 0), QColorRGB(0, 0, 255)])
        precondition(photo.width == 2 && photo.height == 3 && photo.sample(x: 0, y: 0) == nil)
        try write([10, 20, 30, 0], width: 1, to: url)
        let transparent = try await QColorPhoto.read(url, paletteOnly: true)
        precondition(transparent.palette.isEmpty)
        let colors = (0..<32).flatMap { i -> [UInt8] in [UInt8(i % 8 * 32), UInt8(i / 8 * 32), 0, 255] }
        try write(colors, width: 8, to: url)
        let many = try await QColorPhoto.read(url, paletteOnly: true)
        precondition(many.palette.count == 12 && Set(many.palette.map(\.hex)).count == 12)

        // Minor noise at bin edges must not fill all 12 slots and hide a distinct accent.
        var noisy = [UInt8]()
        for (base, count) in [(128, 6), (32, 3)] {
            for _ in 0..<count {
                for i in 0..<8 {
                    noisy += [UInt8(base + (i & 1 == 0 ? -2 : 2)),
                              UInt8(base + 32 + (i & 2 == 0 ? -2 : 2)),
                              UInt8(base + 64 + (i & 4 == 0 ? -2 : 2)), 255]
                }
            }
        }
        noisy += [255, 0, 0, 255]
        try write(noisy, width: noisy.count / 4, to: url)
        let grouped = try await QColorPhoto.read(url, paletteOnly: true)
        precondition(grouped.palette.map(\.hex) == ["#80A0C0", "#204060", "#FF0000"])

        // Premultiplying first would collapse these two bins into #204060.
        try write([31, 63, 95, 128, 32, 64, 96, 255, 31, 63, 95, 128], width: 3, orientation: 6, to: url)
        let distinct = try await QColorPhoto.read(url, paletteOnly: true)
        precondition(distinct.palette.map(\.hex) == ["#1F3F5F", "#204060"])
        try write([8, 16, 24, 255, 24, 0, 8, 128, 255, 0, 0, 15, 0, 255, 0, 16], width: 4, to: url)
        let weighted = try await QColorPhoto.read(url, paletteOnly: true)
        precondition(weighted.palette.map(\.hex) == ["#0D0B13", "#00FF00"])

        // Alternating red and blue pixels look purple in a reduced preview.
        // The last row is in a second processing strip and breaks the tie.
        var row: [UInt8] = []
        for _ in 0..<1200 { row += [255, 0, 0, 255, 0, 0, 255, 255] }
        var stripes = [UInt8]()
        stripes.reserveCapacity(2400 * 601 * 4)
        for _ in 0..<600 { stripes.append(contentsOf: row) }
        for _ in 0..<1200 { stripes += [255, 0, 0, 255, 0, 255, 0, 255] }
        try write(stripes, width: 2400, orientation: 6, to: url)
        let striped = try await QColorPhoto.read(url, paletteOnly: true)
        precondition(striped.image.height == 1200 && striped.width == 601 && striped.height == 2400)
        precondition(striped.palette.map(\.hex) == ["#FF0000", "#0000FF", "#00FF00"])
        print("palette: 1,442,400 original samples, no interpolated colors, weighted means, 12-color limit.")
    }

    private static func profilesAndDamage(_ url: URL) async throws {
        try write([175, 109, 12, 255], width: 1, space: CGColorSpace.displayP3, to: url)
        let p3 = try await QColorPhoto.read(url, paletteOnly: false)
        let value = p3.sample(x: 0, y: 0)!.rgb
        precondition(abs(Int(value.red) - 186) <= 1 && abs(Int(value.green) - 105) <= 1 && value.blue <= 1)
        let p3Palette = try await QColorPhoto.read(url, paletteOnly: true)
        precondition(p3Palette.palette == [value])
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await QColorPhoto.read(url, paletteOnly: true)
        }
        do {
            _ = try await cancelled.value
            throw QError("Cancelled image analysis completed unexpectedly.")
        } catch is CancellationError {}

        let bytes = (0..<4096).flatMap { i -> [UInt8] in [UInt8(i % 256), UInt8(i / 16), UInt8(i % 200), 255] }
        for type in [UTType.png, UTType.jpeg] {
            let file = url.deletingPathExtension().appendingPathExtension(type.preferredFilenameExtension!)
            try write(bytes, width: 64, type: type, to: file)
            let good = try await QColorPhoto.read(file, paletteOnly: false)
            let color = good.sample(x: 63, y: 63)!.rgb
            precondition(color.red > 200 && color.green > 200 && color.blue < 150)
            let data = try Data(contentsOf: file)
            try data.prefix(data.count * 3 / 4).write(to: file)
            for mode in [false, true] {
                let broken = try? await QColorPhoto.read(file, paletteOnly: mode)
                precondition(broken == nil, "A partial image must not supply pixel values.")
            }
        }
        try Data([0, 1, 2]).write(to: url)
        for mode in [false, true] {
            let invalid = try? await QColorPhoto.read(url, paletteOnly: mode)
            precondition(invalid == nil)
        }
        print("image inputs: Display P3 to sRGB, JPEG and PNG, truncated frames, invalid bytes and cancellation.")
    }

    private static func exports(_ scratch: URL) async throws {
        let a = QColorRGB(11, 50, 207), b = QColorRGB(186, 27, 108)
        let gradient = "linear-gradient(273deg, #0B32CF, #BA1B6C)"
        let ramp = ["#D6DCF7", "#ADBAEF", "#8598E7", "#5C76DF", "#3354D7", "#0B32CF",
                    "#0929AC", "#07218A", "#051967", "#031045", "#010822"]
        let lines = ramp.enumerated().map { "  --shade-\($0.offset + 1): \($0.element);" }.joined(separator: "\n")
        let cases: [(QColorOutput, String, String)] = [
            (.color(a), "#0B32CF", ":root {\n  --color: #0B32CF;\n}"),
            (.shades(a), ramp.joined(separator: "\n"), ":root {\n\(lines)\n}"),
            (.contrast(a, b), "#0B32CF\n#BA1B6C", ".quant-text {\n  color: #0B32CF;\n  background-color: #BA1B6C;\n}"),
            (.gradient(a, b, angle: 273), "#0B32CF\n#BA1B6C", ".quant-gradient {\n  background: \(gradient);\n}"),
            (.palette([b, a]), "#BA1B6C\n#0B32CF", ":root {\n  --palette-1: #BA1B6C;\n  --palette-2: #0B32CF;\n}")
        ]
        for (result, hex, css) in cases {
            precondition(result.hex == hex && result.copyCSS == (result.name == "Gradient" ? gradient : css))
            for type in [QColorOutput.Format.css, .txt] {
                let url = scratch.appendingPathComponent(result.name).appendingPathExtension(type.rawValue)
                let path = try await result.write(type, to: url)
                let expected = Data(((type == .css ? css : hex) + "\n").utf8)
                let actual = try Data(contentsOf: url)
                precondition(url == path && expected == actual)
                let duplicate = try? await result.write(type == .css ? .txt : .css, to: url)
                let preserved = try Data(contentsOf: url)
                precondition(duplicate == nil && preserved == expected)
            }
        }
        let target = scratch.appendingPathComponent("cancelled.css")
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await QColorOutput.color(a).write(.css, to: target)
        }
        do {
            _ = try await cancelled.value
            throw QError("Cancelled export completed unexpectedly.")
        } catch is CancellationError {}
        precondition(!FileManager.default.fileExists(atPath: target.path))
        print("exports: byte-for-byte contents of 10 CSS/TXT files, copy strings, collision and cancellation handling.")
    }
}
