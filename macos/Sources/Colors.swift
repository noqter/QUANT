import Accelerate
import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// All numeric input, swatches, copied values and pixel samples refer to 8-bit sRGB.
struct QColorRGB: Equatable, Sendable {
    var red: UInt8
    var green: UInt8
    var blue: UInt8

    init(_ red: UInt8, _ green: UInt8, _ blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init?(_ text: String) {
        guard text.utf8.count <= 128 else { return nil }
        var input = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hex = input.hasPrefix("#") ? input.dropFirst() : input[...]
        if (hex.count == 6 || hex.count == 3), hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            let code = hex.count == 3 ? hex.map { "\($0)\($0)" }.joined() : String(hex)
            guard let value = UInt32(code, radix: 16) else { return nil }
            self.init(UInt8(value >> 16), UInt8((value >> 8) & 255), UInt8(value & 255))
            return
        }
        if input.hasPrefix("rgb("), input.hasSuffix(")") {
            input = String(input.dropFirst(4).dropLast())
        }
        let parts = input.contains(",")
            ? input.split(separator: ",", omittingEmptySubsequences: false)
            : input.split(whereSeparator: \.isWhitespace)
        let components = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard components.count == 3,
              components.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let r = UInt8(components[0]), let g = UInt8(components[1]), let b = UInt8(components[2])
        else { return nil }
        self.init(r, g, b)
    }

    init?(_ color: Color) {
        guard let sample = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func byte(_ value: CGFloat) -> UInt8 { UInt8((min(1, max(0, value)) * 255).rounded()) }
        self.init(byte(sample.redComponent), byte(sample.greenComponent), byte(sample.blueComponent))
    }

    var hex: String { String(format: "#%02X%02X%02X", red, green, blue) }
    var rgb: String { "rgb(\(red), \(green), \(blue))" }
    var color: Color { Color(.sRGB, red: Double(red)/255, green: Double(green)/255, blue: Double(blue)/255) }

    var luminance: Double {
        func linear(_ byte: UInt8) -> Double {
            let value = Double(byte)/255
            return value <= 0.04045 ? value/12.92 : pow((value + 0.055)/1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    func contrast(with other: Self) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    var shades: [Self] {
        (-5...5).map { step in
            func mix(_ component: UInt8) -> UInt8 {
                let target = step < 0 ? 255 : 0
                let value = Int(component) * (6 - abs(step)) + target * abs(step)
                // Match QUANT's original conversion to an 8-bit channel, which
                // drops the fractional part after mixing each sixth.
                return UInt8(value / 6)
            }
            return Self(mix(red), mix(green), mix(blue))
        }
    }

    // CSS angles run clockwise from the top. Project the box's corners onto the gradient axis.
    static func endpoints(angle: Double, size: CGSize) -> (start: UnitPoint, end: UnitPoint) {
        let radians = angle * .pi / 180
        let dx = sin(radians), dy = -cos(radians)
        let length = abs(dx) * size.width + abs(dy) * size.height
        let x = dx * length / (2 * max(size.width, 1))
        let y = dy * length / (2 * max(size.height, 1))
        return (UnitPoint(x: 0.5 - x, y: 0.5 - y), UnitPoint(x: 0.5 + x, y: 0.5 + y))
    }

    static func cssVariables(_ colors: [Self], name: String) -> String {
        let lines = colors.enumerated().map { "  --\(name)-\($0.offset + 1): \($0.element.hex);" }
        return ":root {\n" + lines.joined(separator: "\n") + "\n}"
    }
}

struct QColorPixel: Equatable, Sendable {
    let rgb: QColorRGB
    let alpha: UInt8

    var hexa: String { rgb.hex + String(format: "%02X", alpha) }
    var opacity: String {
        if alpha == 0 { return "0%" }
        if alpha == 255 { return "100%" }
        return String(format: "%.1f%%", Double(alpha) * 100 / 255)
    }
}

struct QColorContrast {
    let ratio: Double
    init(_ text: QColorRGB, _ background: QColorRGB) {
        ratio = text.contrast(with: background)
    }

    func passes(_ minimum: Double) -> Bool { ratio >= minimum }

    var formatted: String {
        // A failing 4.499888… must not be shown or copied as a passing 4.50.
        let rounded = (ratio * 100).rounded() / 100
        if [3, 4.5, 7].contains(rounded), ratio < rounded {
            return String(format: "%.4f : 1", (ratio * 10_000).rounded(.down) / 10_000)
        }
        return String(format: "%.2f : 1", ratio)
    }
}

// Hex stops in the exported CSS use sRGB interpolation. SwiftUI's default
// gradient interpolation can produce a different midpoint for saturated colors.
struct QColorGradientPreview: View {
    let start: QColorRGB
    let end: QColorRGB
    let angle: Double

    var body: some View {
        Canvas { context, size in
            let components = [start.red, start.green, start.blue, 255,
                              end.red, end.green, end.blue, 255].map { CGFloat($0) / 255 }
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let gradient = CGGradient(colorSpace: space, colorComponents: components,
                                            locations: nil, count: 2) else { return }
            let line = QColorRGB.endpoints(angle: angle, size: size)
            context.withCGContext { graphics in
                graphics.drawLinearGradient(gradient,
                    start: CGPoint(x: line.start.x * size.width, y: line.start.y * size.height),
                    end: CGPoint(x: line.end.x * size.width, y: line.end.y * size.height),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
        }
    }
}

/// One source for the strings shown in the panel, copied, and written to disk.
struct QColorOutput: Sendable {
    enum Format: String, Sendable { case css, txt }
    let name: String
    let values: [QColorRGB]
    let css: String
    var expression: String? = nil
    var copyCSS: String { expression ?? css }
    var hex: String { values.map(\.hex).joined(separator: "\n") }

    static func color(_ color: QColorRGB) -> Self {
        Self(name: "Color", values: [color], css: ":root {\n  --color: \(color.hex);\n}")
    }

    static func shades(_ color: QColorRGB) -> Self {
        let values = color.shades
        return Self(name: "Shades", values: values, css: QColorRGB.cssVariables(values, name: "shade"))
    }

    static func palette(_ values: [QColorRGB]) -> Self {
        Self(name: "Photo palette", values: values, css: QColorRGB.cssVariables(values, name: "palette"))
    }

    static func contrast(_ text: QColorRGB, _ background: QColorRGB) -> Self {
        let css = ".quant-text {\n  color: \(text.hex);\n  background-color: \(background.hex);\n}"
        return Self(name: "Contrast", values: [text, background], css: css)
    }

    static func gradient(_ start: QColorRGB, _ end: QColorRGB, angle: Int) -> Self {
        let expression = "linear-gradient(\(angle)deg, \(start.hex), \(end.hex))"
        let css = ".quant-gradient {\n  background: \(expression);\n}"
        return Self(name: "Gradient", values: [start, end], css: css, expression: expression)
    }

    func write(_ type: Format, to destination: URL? = nil) async throws -> URL {
        try Task.checkCancellation()
        let url = try destination ?? Q.uniqueOutput(name, ext: type.rawValue)
        let text = type == .css ? css : hex
        try Data((text + "\n").utf8).write(to: url, options: .withoutOverwriting)
        return url
    }
}

struct QColorPhoto: Sendable {
    let image: CGImage
    let orientation: CGAffineTransform
    let width: Int
    let height: Int
    let palette: [QColorRGB]
    private let pixels: Data?

    // Replacing a large photo while it is still decoding must not start a second
    // full-resolution allocation before the cancelled read releases its buffers.
    private actor Decoder {
        static let shared = Decoder()

        func read(_ url: URL, paletteOnly: Bool) throws -> QColorPhoto {
            try Task.checkCancellation()
            return try autoreleasepool { try QColorPhoto(url, paletteOnly: paletteOnly) }
        }
    }

    static func read(_ url: URL, paletteOnly: Bool) async throws -> Self {
        try await Decoder.shared.read(url, paletteOnly: paletteOnly)
    }

    private init(_ url: URL, paletteOnly: Bool) throws {
        guard url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0
        else { throw QError("Could not read the image. Choose a local photo in a supported format.") }
        guard w <= 400_000_000 / h else { throw QError("Choose an image up to 400 megapixels.") }
        if CGImageSourceGetType(source) as String? == UTType.png.identifier {
            try Self.checkPNGEnd(url)
        }

        let exif = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(exif)
        width = rotated ? h : w
        height = rotated ? w : h
        // The histogram reads the original pixels. An interpolated thumbnail can turn
        // red and blue pixels purple or round translucent colors into adjacent bins.
        let options = [kCGImageSourceShouldCache: paletteOnly, kCGImageSourceShouldCacheImmediately: paletteOnly]
        guard let decoded = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary),
              decoded.width == w, decoded.height == h else {
            throw QError("The image could not be decoded at its expected size.")
        }
        try Task.checkCancellation()
        if paletteOnly {
            orientation = .identity
            palette = try Self.dominantColors(decoded)
            pixels = nil
            try Task.checkCancellation()
            guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: min(1200, max(w, h)),
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary) else { throw QError("Could not prepare the photo for display.") }
            image = preview
        } else {
            switch exif {
            case 2: orientation = CGAffineTransform(scaleX: -1, y: 1)
            case 3: orientation = CGAffineTransform(scaleX: -1, y: -1)
            case 4: orientation = CGAffineTransform(scaleX: 1, y: -1)
            case 5: orientation = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
            case 6: orientation = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
            case 7: orientation = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: 0, ty: 0)
            case 8: orientation = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
            default: orientation = .identity
            }
            let rgba = try Self.rgba(decoded)
            // Share one immutable sRGB buffer between display and sampling.
            guard let provider = CGDataProvider(data: rgba as CFData),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                       bytesPerRow: w * 4, space: space, bitmapInfo: Self.flags, provider: provider,
                                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw QError("Could not prepare the photo for display.") }
            image = bitmap
            pixels = rgba
            palette = []
        }
        guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw QError("The image is incomplete or damaged. Choose a complete original file.")
        }
        try Task.checkCancellation()
    }

    // ImageIO can report a truncated PNG as complete while filling its missing
    // rows with black. Verify a complete IEND chunk without loading the file.
    private static func checkPNGEnd(_ url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        var offset: UInt64 = 8
        while offset + 12 <= length {
            try Task.checkCancellation()
            try file.seek(toOffset: offset)
            guard let header = try file.read(upToCount: 8), header.count == 8 else { break }
            let size = header.prefix(4).reduce(UInt64(0)) { $0 * 256 + UInt64($1) }
            if size == 0, header.suffix(4).elementsEqual("IEND".utf8) { return }
            offset += size + 12
        }
        throw QError("The PNG is incomplete. Choose a complete original file.")
    }

    private static let flags = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue).union(.byteOrder32Big)

    private static func rgba(_ decoded: CGImage) throws -> Data {
        // Request straight alpha. Drawing a PNG into a premultiplied context first would
        // discard hidden channels and round the RGB values of translucent pixels.
        let stride = decoded.width * 4
        let length = stride * decoded.height
        guard let storage = malloc(length) else {
            throw QError("Not enough memory to inspect this photo. Try a smaller image.")
        }
        var rgba = Data(bytesNoCopy: storage, count: length, deallocator: .free)
        let status = rgba.withUnsafeMutableBytes { bytes in
            var buffer = vImage_Buffer(data: bytes.baseAddress, height: vImagePixelCount(decoded.height),
                                       width: vImagePixelCount(decoded.width), rowBytes: stride)
            var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: nil,
                                              bitmapInfo: flags, version: 0, decode: nil, renderingIntent: .defaultIntent)
            return vImageBuffer_InitWithCGImage(&buffer, &format, nil, decoded, vImage_Flags(kvImageNoAllocate))
        }
        guard status == kvImageNoError else { throw QError("Could not convert the photo to sRGB.") }
        try Task.checkCancellation()
        return rgba
    }

    // Group similar pixels into 8 × 8 × 8 bins, weighting each by visible coverage.
    private static func dominantColors(_ image: CGImage) throws -> [QColorRGB] {
        struct Bin {
            var weight = 0, red = 0, green = 0, blue = 0
            var color: QColorRGB {
                func mean(_ sum: Int) -> UInt8 { UInt8((sum + weight / 2) / weight) }
                return QColorRGB(mean(red), mean(green), mean(blue))
            }
        }
        var bins = Array(repeating: Bin(), count: 512)
        // Convert rows in strips to keep the extra sRGB working buffer small.
        let rows = max(1, 1_440_000 / image.width)
        for y in stride(from: 0, to: image.height, by: rows) {
            try Task.checkCancellation()
            let rect = CGRect(x: 0, y: y, width: image.width, height: min(rows, image.height - y))
            guard let strip = image.cropping(to: rect) else { throw QError("Could not read the photo pixels.") }
            try rgba(strip).withUnsafeBytes { bytes in
                let values = bytes.bindMemory(to: UInt8.self)
                for i in stride(from: 0, to: values.count, by: 4) {
                    let alpha = Int(values[i + 3])
                    guard alpha > 15 else { continue }
                    let r = Int(values[i]), g = Int(values[i + 1]), b = Int(values[i + 2])
                    let key = (r >> 5) * 64 + (g >> 5) * 8 + (b >> 5)
                    bins[key].weight += alpha
                    bins[key].red += r * alpha
                    bins[key].green += g * alpha
                    bins[key].blue += b * alpha
                }
            }
        }
        let ranked = bins.filter { $0.weight > 0 }.sorted { $0.weight > $1.weight }
        guard ranked.count > 12 else { return ranked.map(\.color) }

        // A little noise around a bin boundary can put one hue in eight bins.
        // In a crowded palette, combine means within half a bin and rank again
        // by their total visible area. Keep smaller palettes intact.
        var groups = [Bin]()
        for bin in ranked {
            let color = bin.color
            var nearest: Int?
            var distance = 16 * 16
            for i in groups.indices {
                let other = groups[i].color
                let dr = Int(color.red) - Int(other.red)
                let dg = Int(color.green) - Int(other.green)
                let db = Int(color.blue) - Int(other.blue)
                let squared = dr * dr + dg * dg + db * db
                if squared < distance {
                    nearest = i
                    distance = squared
                }
            }
            if let i = nearest {
                groups[i].weight += bin.weight
                groups[i].red += bin.red
                groups[i].green += bin.green
                groups[i].blue += bin.blue
            } else {
                groups.append(bin)
            }
        }
        return groups.sorted { $0.weight > $1.weight }.prefix(12).map(\.color)
    }

    // The full-size decoder keeps the original row order. Map the displayed coordinates
    // back to the file for both the magnified crop and its sample.
    private func raw(_ x: Int, _ y: Int) -> (x: Int, y: Int) {
        let centered = CGPoint(x: CGFloat(x) + 0.5 - CGFloat(width) / 2,
                               y: CGFloat(y) + 0.5 - CGFloat(height) / 2)
        let point = centered.applying(orientation.inverted())
        return (Int(point.x + CGFloat(image.width) / 2), Int(point.y + CGFloat(image.height) / 2))
    }

    func sample(x: Int, y: Int) -> QColorPixel? {
        guard let pixels, (0..<width).contains(x), (0..<height).contains(y) else { return nil }
        let p = raw(x, y)
        let i = (p.y * image.width + p.x) * 4
        return QColorPixel(rgb: QColorRGB(pixels[i], pixels[i + 1], pixels[i + 2]), alpha: pixels[i + 3])
    }

    func crop(_ rect: CGRect) -> CGImage? {
        let clipped = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !clipped.isEmpty, pixels != nil else { return nil }
        if clipped.width == CGFloat(width), clipped.height == CGFloat(height) { return image }
        let a = raw(Int(clipped.minX), Int(clipped.minY))
        let b = raw(Int(clipped.maxX) - 1, Int(clipped.maxY) - 1)
        return image.cropping(to: CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                         width: abs(a.x - b.x) + 1, height: abs(a.y - b.y) + 1))
    }
}

private struct QColorCopy: View {
    let title: String
    let value: String
    @State private var copied = false

    var body: some View {
        Button {
            Q.copy(value)
            copied = true
        } label: {
            Label(title, systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .help(copied ? "Copied" : title)
        .accessibilityValue(copied ? "Copied" : "")
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { copied = false }
        }
    }
}

private struct QColorExports: View {
    let output: QColorOutput
    @State private var fileType: QColorOutput.Format?
    @State private var saved: URL?
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                QColorCopy(title: output.values.count == 1 ? "Copy HEX" : "Copy all HEX", value: output.hex)
                if output.values.count == 1 { QColorCopy(title: "Copy RGB", value: output.values[0].rgb) }
                QColorCopy(title: "Copy CSS", value: output.copyCSS)
                Spacer()
                Menu("Export") {
                    Button("CSS file") { fileType = .css }
                    Button("HEX list (.txt)") { fileType = .txt }
                }
                .fixedSize()
                .disabled(fileType != nil)
            }
            if let saved { ResultFile(url: saved) }
            if let issue { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
        }
        .task(id: fileType) {
            guard let fileType else { return }
            saved = nil
            issue = nil
            do {
                saved = try await output.write(fileType)
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
            self.fileType = nil
        }
    }
}

private struct QColorSwatch: View {
    let value: QColorRGB
    var detail: String? = nil
    @State private var copied = false

    var body: some View {
        Button {
            Q.copy(value.hex)
            copied = true
        } label: {
            HStack {
                Text(copied ? "Copied" : value.hex).font(.system(.body, design: .monospaced).weight(.medium))
                if let detail {
                    Spacer()
                    Text(detail).font(.callout)
                }
            }
            .foregroundStyle(value.luminance > 0.179 ? Color.black : Color.white)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: detail == nil ? 50 : 28)
            .background(value.color)
            .overlay(RoundedRectangle(cornerRadius: detail == nil ? 8 : 0).strokeBorder(.primary.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Copy \(value.hex)")
        .accessibilityLabel("Copy \(value.hex) \(detail ?? "")")
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { copied = false }
        }
    }
}

private struct QColorInput: View {
    let title: String
    @Binding var text: String

    private var picker: Binding<Color> {
        Binding(get: { QColorRGB(text)?.color ?? .black }, set: {
            if let value = QColorRGB($0) { text = value.hex }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            HStack(spacing: 8) {
                ColorPicker(title, selection: picker, supportsOpacity: false)
                    .labelsHidden()
                    .controlSize(.large)
                TextField("HEX or RGB", text: $text)
                    .font(.system(.body, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("\(title) HEX or RGB")
                QColorCopy(title: "Copy \(title.lowercased()) HEX", value: QColorRGB(text)?.hex ?? "")
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(QColorRGB(text) == nil)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ColorPanel: View {
    let id: String
    @State private var first: String
    @State private var second = "#0C0C10"
    @State private var angle = 135.0

    init(id: String) {
        self.id = id
        _first = State(initialValue: id == "color" ? "#88CCFF" : "#85BCFF")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if id == "finder" || id == "palette" {
                QColorImagePanel(paletteOnly: id == "palette")
            } else {
                let paired = id == "gradient" || id == "contrast"
                HStack(alignment: .bottom, spacing: 16) {
                    QColorInput(title: paired ? (id == "gradient" ? "Start color" : "Text") : "Base color",
                                text: $first)
                    if paired {
                        Button {
                            (first, second) = (second, first)
                        } label: {
                            Label("Swap colors", systemImage: "arrow.left.arrow.right")
                        }
                        .labelStyle(.iconOnly)
                        .help("Swap colors")
                        QColorInput(title: id == "gradient" ? "End color" : "Background", text: $second)
                    }
                }
                if let a = QColorRGB(first), let b = QColorRGB(second) {
                    switch id {
                    case "contrast": contrast(a, b)
                    case "gradient": gradient(a, b)
                    case "shades": shades(a)
                    default: picker(a)
                    }
                } else {
                    Label("Enter a HEX color such as #88CCFF or three RGB values from 0 to 255.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func picker(_ color: QColorRGB) -> some View {
        let output = QColorOutput.color(color)
        return VStack(alignment: .leading, spacing: 16) {
            Text("Enter HEX or RGB, select a color, or adjust the red, green and blue channels.")
                .foregroundStyle(.secondary)
            VStack(spacing: 8) {
                Text(color.hex).font(.system(size: 32, weight: .semibold, design: .monospaced))
                Text(color.rgb).font(.system(.body, design: .monospaced))
            }
            .foregroundStyle(color.luminance > 0.179 ? Color.black : Color.white)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, minHeight: 140)
            .background(color.color, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.12)))
            VStack(spacing: 12) {
                channel("Red", color, \.red)
                channel("Green", color, \.green)
                channel("Blue", color, \.blue)
            }
            QColorExports(output: output).id(output.css)
        }
    }

    private func channel(_ title: String, _ color: QColorRGB, _ path: WritableKeyPath<QColorRGB, UInt8>) -> some View {
        let value = Binding<Double>(get: { Double(color[keyPath: path]) }, set: { v in
            var adjusted = QColorRGB(first) ?? color
            adjusted[keyPath: path] = UInt8(clamping: Int(v.rounded()))
            first = adjusted.hex
        })
        return HStack {
            Text(title).frame(width: 50, alignment: .leading)
            Slider(value: value, in: 0...255).accessibilityLabel(title)
            Text(String(color[keyPath: path])).monospacedDigit().frame(width: 34, alignment: .trailing)
            Stepper(title, value: value, in: 0...255).labelsHidden()
        }
    }

    private func shades(_ color: QColorRGB) -> some View {
        let output = QColorOutput.shades(color)
        let colors = output.values
        return VStack(alignment: .leading, spacing: 14) {
            Text("Click a shade to copy its HEX value.").foregroundStyle(.secondary)
            VStack(spacing: 0) {
                ForEach(colors.indices, id: \.self) { i in
                    let percent = Int((Double(abs(i - 5)) * 100 / 6).rounded())
                    let label = i == 5 ? "Base color" : "\(percent)% " + (i < 5 ? "white" : "black")
                    QColorSwatch(value: colors[i], detail: label).id(colors[i].hex)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9))
            QColorExports(output: output).id(output.css)
        }
    }

    private func gradient(_ start: QColorRGB, _ end: QColorRGB) -> some View {
        let output = QColorOutput.gradient(start, end, angle: Int(angle))
        return VStack(alignment: .leading, spacing: 16) {
            QColorGradientPreview(start: start, end: end, angle: angle)
            .frame(height: 208)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.12)))
            .accessibilityLabel("Gradient from \(start.hex) to \(end.hex) at \(Int(angle)) degrees")
            HStack(spacing: 12) {
                Text("Angle")
                Slider(value: Binding(get: { angle }, set: { angle = $0.rounded() }), in: 0...360)
                    .accessibilityLabel("Angle")
                Text("\(Int(angle))°").monospacedDigit().frame(width: 45, alignment: .trailing)
                Stepper("Angle in degrees", value: $angle, in: 0...360).labelsHidden()
            }
            Text(output.copyCSS)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            QColorExports(output: output).id(output.css)
        }
    }

    private func contrast(_ text: QColorRGB, _ background: QColorRGB) -> some View {
        let ratio = QColorContrast(text, background)
        let formatted = ratio.formatted
        let output = QColorOutput.contrast(text, background)
        return VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 8) {
                Text("Aa").font(.system(size: 66, weight: .semibold))
                Text("The quick brown fox jumps over the lazy dog.").font(.system(size: 16))
            }
            .foregroundStyle(text.color)
            .frame(maxWidth: .infinity, minHeight: 158)
            .background(background.color, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.12)))
            HStack {
                Text(formatted).font(.title2.monospacedDigit().weight(.semibold))
                Text("Contrast ratio").foregroundStyle(.secondary)
                Spacer()
                QColorCopy(title: "Copy ratio", value: formatted)
            }
            GroupBox {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                    GridRow {
                        Text("WCAG").frame(maxWidth: .infinity, alignment: .leading)
                        Text("AA").frame(maxWidth: .infinity, alignment: .leading)
                        Text("AAA").frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.headline)
                    GridRow {
                        Text("Normal text")
                        check(ratio, 4.5)
                        check(ratio, 7)
                    }
                    GridRow {
                        Text("Large text")
                        check(ratio, 3)
                        check(ratio, 4.5)
                    }
                }.padding(8)
            }
            QColorExports(output: output).id(output.css)
        }
    }

    private func check(_ ratio: QColorContrast, _ minimum: Double) -> some View {
        let passes = ratio.passes(minimum)
        return HStack(spacing: 5) {
            Label(passes ? "Pass" : "Fail", systemImage: passes ? "checkmark.circle" : "xmark.circle")
            Text(String(format: "(%g:1)", minimum)).foregroundStyle(.secondary)
        }
    }
}

private struct QColorImagePanel: View {
    let paletteOnly: Bool
    @State private var source: URL?
    @State private var request = UUID()
    @State private var photo: QColorPhoto?
    @State private var issue: String?
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                Button("Choose photo…", systemImage: "photo") {
                    Q.pickFile([.image]) { load($0) }
                }
                .buttonStyle(.borderedProminent)
                if let source {
                    Text(source.lastPathComponent).lineLimit(1).truncationMode(.middle).help(source.path)
                    Spacer(minLength: 0)
                    if let photo {
                        Text("\(photo.width) × \(photo.height) px").foregroundStyle(.secondary).fixedSize()
                    }
                    Button("Remove photo", systemImage: "xmark.circle") { load(nil) }
                        .buttonStyle(.borderless)
                        .labelStyle(.iconOnly)
                        .help("Remove photo")
                }
            }
            if let photo {
                if paletteOnly {
                    palette(photo)
                } else {
                    QColorFinder(photo: photo).id(request)
                }
            } else if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            } else if source != nil {
                ProgressView("Reading photo…").frame(maxWidth: .infinity, minHeight: 160)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: paletteOnly ? "paintpalette" : "eyedropper").font(.largeTitle)
                    Text("Drop a photo here").font(.headline)
                    Text(paletteOnly
                         ? "Extract up to 12 colors from the first frame."
                         : "Inspect a photo at full resolution and copy sRGB values.")
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 182)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(
                    .secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [6, 4])))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL else { return false }
            load(url)
            return true
        } isTargeted: { targeted = $0 }
        .task(id: request) {
            guard let source else { return }
            do {
                let read = try await QColorPhoto.read(source, paletteOnly: paletteOnly)
                if !Task.isCancelled { photo = read }
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }

    private func load(_ url: URL?) {
        photo = nil
        issue = nil
        source = url
        request = UUID()
    }

    @ViewBuilder private func palette(_ photo: QColorPhoto) -> some View {
        Image(decorative: photo.image, scale: 1)
            .resizable().scaledToFit()
            .frame(maxWidth: .infinity, minHeight: 192, maxHeight: 192)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        if photo.palette.isEmpty {
            Text("No visible colors found. Choose a photo with less transparency.").foregroundStyle(.secondary)
        } else {
            Text("Most common colors first. Click a swatch to copy its HEX value.").foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), spacing: 8)], spacing: 8) {
                ForEach(photo.palette, id: \.hex) { color in
                    QColorSwatch(value: color).clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            QColorExports(output: .palette(photo.palette))
        }
    }
}

// Store one mapping for layout, cropping, hit testing and the selection marker.
// Even at high magnification only the visible rows and columns are passed to SwiftUI.
struct QColorViewport {
    let scale: CGFloat
    let fit: CGFloat
    let visible: CGRect
    let crop: CGRect
    let frame: CGRect
    let canvas: CGSize
    let displayScale: CGFloat
    var actualSize: CGFloat { 1 / displayScale }
    var minimum: CGFloat { min(fit, actualSize) }
    var maximum: CGFloat { max(fit, 48) }
    var physicalScale: CGFloat { scale * displayScale }

    init(image: CGSize, canvas: CGSize, zoom: CGFloat?, center: CGPoint?, displayScale: CGFloat = 1) {
        self.canvas = canvas
        self.displayScale = displayScale
        fit = min(max(1, canvas.width) / image.width, max(1, canvas.height) / image.height)
        let factor = max(min(fit, 1 / displayScale), min(max(48, fit), zoom ?? fit))
        scale = factor
        let w = min(image.width, canvas.width / factor), h = min(image.height, canvas.height / factor)
        let focus = center ?? CGPoint(x: image.width / 2, y: image.height / 2)
        let x = min(image.width - w, max(0, focus.x - w / 2))
        let y = min(image.height - h, max(0, focus.y - h / 2))
        visible = CGRect(x: x, y: y, width: w, height: h)
        crop = visible.integral.intersection(CGRect(origin: .zero, size: image))
        // The image and hit testing must agree on which side of a device-pixel
        // boundary a tap falls. Centering a source pixel can leave a half-pixel origin.
        func aligned(_ value: CGFloat, _ length: CGFloat, _ target: CGFloat) -> CGFloat {
            let physical = factor * displayScale
            guard physical >= 1 else { return value }
            // At fractional zoom a device-pixel center can lie exactly between
            // two source pixels. Resolve the tie to the right/bottom in both
            // Core Graphics and the coordinate calculation.
            let tieBreak: CGFloat = physical == physical.rounded() ? 0 : 1 / 2048
            // Do not let rounding leave a partially covered last row or column.
            let overhang = max(0, (length - target) * displayScale)
            let origin = max((value * displayScale).rounded(), -floor(overhang + tieBreak))
            return (origin - tieBreak) / displayScale
        }
        let width = crop.width * factor, height = crop.height * factor
        frame = CGRect(x: aligned((canvas.width - w * factor) / 2 + (crop.minX - x) * factor, width, canvas.width),
                       y: aligned((canvas.height - h * factor) / 2 + (crop.minY - y) * factor, height, canvas.height),
                       width: width, height: height)
    }

    func position(x: Int, y: Int) -> CGPoint {
        CGPoint(x: frame.minX + (CGFloat(x) + 0.5 - crop.minX) * scale,
                y: frame.minY + (CGFloat(y) + 0.5 - crop.minY) * scale)
    }

    func pixel(at point: CGPoint) -> (x: Int, y: Int)? {
        guard CGRect(origin: .zero, size: canvas).contains(point) else { return nil }
        func center(_ value: CGFloat) -> CGFloat {
            physicalScale >= 1 ? (floor(value * displayScale) + 0.5) / displayScale : value
        }
        let pixel = CGPoint(x: center(point.x), y: center(point.y))
        guard frame.contains(pixel) else { return nil }
        return (Int(crop.minX + (pixel.x - frame.minX) / scale),
                Int(crop.minY + (pixel.y - frame.minY) / scale))
    }

    func panned(by translation: CGSize) -> CGPoint {
        CGPoint(x: visible.midX - translation.width / scale, y: visible.midY - translation.height / scale)
    }
}

// Keep the canvas anchored to the viewport. Giving it the fractional size of a
// magnified crop would let SwiftUI round the origin separately from hit testing.
struct QColorImageTile: View {
    let image: CGImage
    let orientation: CGAffineTransform
    let viewport: QColorViewport

    var body: some View {
        Canvas { context, _ in
            context.withCGContext { graphics in
                graphics.interpolationQuality = viewport.physicalScale >= 1 ? .none : .high
                graphics.translateBy(x: viewport.frame.midX, y: viewport.frame.midY)
                graphics.scaleBy(x: viewport.scale, y: viewport.scale)
                graphics.concatenate(orientation)
                graphics.scaleBy(x: 1, y: -1)
                let w = CGFloat(image.width), h = CGFloat(image.height)
                graphics.draw(image, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
            }
        }
        .frame(width: viewport.canvas.width, height: viewport.canvas.height)
    }
}

private struct QColorFinder: View {
    let photo: QColorPhoto
    @Environment(\.displayScale) private var displayScale
    @State private var x: Int
    @State private var y: Int
    @State private var center: CGPoint?
    @State private var zoom: CGFloat?
    @GestureState private var pan = CGSize.zero
    @GestureState private var pinch: CGFloat = 1
    @FocusState private var focused: Bool

    init(photo: QColorPhoto) {
        self.photo = photo
        _x = State(initialValue: photo.width / 2)
        _y = State(initialValue: photo.height / 2)
    }

    private var selected: CGPoint { CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Click a pixel, then use the arrow keys to fine-tune. Pinch to zoom and drag to pan.")
                .foregroundStyle(.secondary)
            GeometryReader { proxy in
                let size = CGSize(width: photo.width, height: photo.height)
                let canvas = CGSize(width: max(1, proxy.size.width), height: 254)
                let base = QColorViewport(image: size, canvas: canvas, zoom: zoom, center: center,
                                          displayScale: displayScale)
                let view = QColorViewport(image: size, canvas: canvas, zoom: base.scale * pinch,
                                          center: base.panned(by: pan), displayScale: displayScale)
                VStack(spacing: 12) {
                    picture(view, base: base)
                    HStack(spacing: 8) {
                        axis("X", value: $x, limit: photo.width)
                        axis("Y", value: $y, limit: photo.height)
                        Spacer(minLength: 0)
                        Button { scale(view, to: view.scale / 2) } label: { Image(systemName: "minus").frame(width: 14, height: 14) }
                            .help("Zoom out").accessibilityLabel("Zoom out").disabled(view.scale <= view.minimum)
                        Button("Fit") { zoom = nil; center = nil }
                        Button("1:1") { scale(view, to: view.actualSize) }
                            .help("Show one image pixel per display pixel")
                            .accessibilityLabel("Actual pixel size")
                            .disabled(view.scale == view.actualSize)
                        Button { scale(view, to: view.scale * 2) } label: { Image(systemName: "plus").frame(width: 14, height: 14) }
                            .help("Zoom in").accessibilityLabel("Zoom in").disabled(view.scale >= view.maximum)
                        Text(String(format: "%.0f%%", view.physicalScale * 100))
                            .monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 55, alignment: .trailing)
                    }
                }
            }
            .frame(height: 294)
            if let pixel = photo.sample(x: x, y: y) {
                readout(pixel)
            }
        }
    }

    private func picture(_ view: QColorViewport, base: QColorViewport) -> some View {
        ZStack(alignment: .topLeading) {
            if let tile = photo.crop(view.crop) {
                checkerboard
                    .frame(width: view.frame.width, height: view.frame.height)
                    .position(x: view.frame.midX, y: view.frame.midY)
                QColorImageTile(image: tile, orientation: photo.orientation, viewport: view)
                if view.scale >= 12 {
                    grid(view.scale)
                        .frame(width: view.frame.width, height: view.frame.height)
                        .position(x: view.frame.midX, y: view.frame.midY)
                }
            }
            Circle().stroke(.black, lineWidth: 4)
                .overlay(Circle().stroke(.white, lineWidth: 2))
                .frame(width: max(12, view.scale * 0.8), height: max(12, view.scale * 0.8))
                .position(view.position(x: x, y: y))
                .allowsHitTesting(false)
        }
        .frame(width: view.canvas.width, height: view.canvas.height, alignment: .topLeading)
        .background(.quaternary.opacity(0.5))
        .clipped()
        .contentShape(Rectangle())
        .focusable()
        .focused($focused)
        .accessibilityLabel("Photo pixel selection")
        .accessibilityValue("X \(x), Y \(y)")
        .accessibilityHint("Move by one pixel using the arrow keys.")
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            switch press.key {
            case .leftArrow: x = max(0, x - 1)
            case .rightArrow: x = min(photo.width - 1, x + 1)
            case .upArrow: y = max(0, y - 1)
            case .downArrow: y = min(photo.height - 1, y + 1)
            default: return .ignored
            }
            if !view.visible.contains(selected) { center = selected }
            return .handled
        }
        .onTapGesture(coordinateSpace: .local) { point in
            if let pixel = view.pixel(at: point) {
                x = min(pixel.x, photo.width - 1)
                y = min(pixel.y, photo.height - 1)
                focused = true
            }
        }
        .simultaneousGesture(DragGesture(minimumDistance: 3)
            .updating($pan) { event, state, _ in state = event.translation }
            .onEnded { event in center = base.panned(by: event.translation) })
        .simultaneousGesture(MagnifyGesture()
            .updating($pinch) { event, state, _ in state = event.magnification }
            .onEnded { event in
                zoom = max(base.minimum, min(base.maximum, base.scale * event.magnification))
                center = base.panned(by: .zero)
            })
    }

    private var checkerboard: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            var squares = Path()
            for row in 0..<Int(ceil(size.height / 8)) {
                for col in stride(from: row % 2, to: Int(ceil(size.width / 8)), by: 2) {
                    squares.addRect(CGRect(x: col * 8, y: row * 8, width: 8, height: 8))
                }
            }
            context.fill(squares, with: .color(.black.opacity(0.14)))
        }
    }

    private func grid(_ step: CGFloat) -> some View {
        Canvas { context, size in
            var lines = Path()
            for x in stride(from: step, to: size.width, by: step) {
                lines.move(to: CGPoint(x: x, y: 0))
                lines.addLine(to: CGPoint(x: x, y: size.height))
            }
            for y in stride(from: step, to: size.height, by: step) {
                lines.move(to: CGPoint(x: 0, y: y))
                lines.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(lines, with: .color(.black.opacity(0.22)), lineWidth: 0.6)
        }.allowsHitTesting(false)
    }

    private func scale(_ view: QColorViewport, to target: CGFloat) {
        zoom = max(view.minimum, min(view.maximum, target))
        center = selected
        focused = true
    }

    private func axis(_ title: String, value: Binding<Int>, limit: Int) -> some View {
        let bounded = Binding<Int>(get: { value.wrappedValue }, set: {
            value.wrappedValue = min(limit - 1, max(0, $0))
            center = selected
        })
        return HStack(spacing: 5) {
            Text(title).foregroundStyle(.secondary).fixedSize()
            TextField(title, value: bounded, format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder)
                .monospacedDigit().frame(width: 68)
                .help("From 0 to \(limit - 1)")
            Stepper(title, value: bounded, in: 0...(limit - 1)).labelsHidden()
        }.fixedSize()
    }

    private func readout(_ pixel: QColorPixel) -> some View {
        let value = pixel.rgb
        return GroupBox {
            HStack(spacing: 10) {
                Rectangle().fill(value.color.opacity(Double(pixel.alpha)/255))
                    .background { checkerboard }
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.primary.opacity(0.18)))
                VStack(alignment: .leading, spacing: 4) {
                    Text(value.hex).font(.system(.title3, design: .monospaced).weight(.medium))
                    Text("\(value.rgb) · \(pixel.opacity) opacity").foregroundStyle(.secondary).font(.callout)
                }.textSelection(.enabled)
                Spacer(minLength: 0)
                QColorCopy(title: "HEX", value: value.hex)
                QColorCopy(title: "RGB", value: value.rgb)
                if pixel.alpha != 255 {
                    QColorCopy(title: "HEXA", value: pixel.hexa)
                }
            }
            .padding(6)
        }
    }
}
