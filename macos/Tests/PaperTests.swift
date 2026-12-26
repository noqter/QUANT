// Build with Sources/Shared.swift and Sources/Paper.swift. Pass a scratch directory
// and optionally --ocr to exercise the slower Vision recognition path.
import AppKit
import PDFKit
import CoreText
import ImageIO
import UniformTypeIdentifiers

@main
struct PaperTests {
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw QError("Paper test failed — " + message) }
    }

    /// The second page has a large image so compression must reduce real image data.
    static func fixture(at url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 400, height: 520)
        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil),
              let pixels = CGContext(data: nil, width: 900, height: 900, bitsPerComponent: 8, bytesPerRow: 900,
                                     space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
              let bytes = pixels.data else { throw QError("Could not create fixture") }
        arc4random_buf(bytes, 900 * 900)
        guard let image = pixels.makeImage() else { throw QError("Could not create fixture image") }
        for index in 1...2 {
            pdf.beginPDFPage(nil)
            let label = NSAttributedString(string: "Invoice \(1763 + index)",
                                           attributes: [.font: NSFont.systemFont(ofSize: 40)])
            pdf.textPosition = CGPoint(x: 42, y: 314)
            CTLineDraw(CTLineCreateWithAttributedString(label), pdf)
            if index == 2 { pdf.draw(image, in: CGRect(x: 40, y: 40, width: 180, height: 180)) }
            pdf.endPDFPage()
        }
        pdf.closePDF()
    }

    static func rejects(_ engine: PaperEngine, _ files: [URL], _ action: PaperAction,
                        message: String, readOnlyForms: Bool = false) async throws {
        let fm = FileManager.default
        let before = try fm.contentsOfDirectory(atPath: Q.outputDirectory.path).sorted()
        do {
            _ = try await engine.export(files, action: action, readOnlyForms: readOnlyForms)
        } catch {
            try check(error.localizedDescription.contains(message), "Unexpected error — \(error.localizedDescription)")
            let after = try fm.contentsOfDirectory(atPath: Q.outputDirectory.path).sorted()
            try check(before == after, "Failed operation published a partial result")
            return
        }
        throw QError("Expected failure for \(action.rawValue) — \(message)")
    }

    static func bitmap(_ width: Int, _ height: Int) throws -> CGContext {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw QError("Bitmap context") }
        return context
    }

    static func checkPageColor(_ doc: PDFDocument, _ index: Int, expected: [Int], row: Int = 20) throws {
        guard let page = doc.page(at: index) else { throw QError("Missing color page") }
        let context = try bitmap(40, 40)
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        let box = page.bounds(for: .mediaBox)
        context.scaleBy(x: 40 / box.width, y: 40 / box.height)
        page.draw(with: .mediaBox, to: context)
        guard let data = context.data else { throw QError("Missing image bytes") }
        let pixel = data.advanced(by: row * context.bytesPerRow + 80).assumingMemoryBound(to: UInt8.self)
        let actual = (0...2).map { Int(pixel[$0]) }
        try check(zip(expected, actual).allSatisfy { abs($0 - $1) < 30 },
                  "Rendered color of page \(index + 1) was \(actual), expected \(expected)")
    }

    static func images(_ root: URL, _ engine: PaperEngine) async throws {
        let input = root.appendingPathComponent("two pages.tiff")
        guard let encoder = CGImageDestinationCreateWithURL(input as CFURL, UTType.tiff.identifier as CFString, 2, nil)
        else { throw QError("TIFF encoder") }
        for red in [true, false] {
            let ctx = try bitmap(red ? 200 : 100, red ? 100 : 200)
            ctx.setFillColor(red: red ? 1 : 0, green: 0, blue: red ? 0 : 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
            guard let image = ctx.makeImage() else { throw QError("TIFF image") }
            CGImageDestinationAddImage(encoder, image, nil)
        }
        try check(CGImageDestinationFinalize(encoder), "TIFF fixture")
        let converted = try await engine.export([input], action: .convert)
        guard let pdf = PDFDocument(url: converted), pdf.pageCount == 2 else { throw QError("TIFF page count") }
        try checkPageColor(pdf, 0, expected: [255, 0, 0])
        try checkPageColor(pdf, 1, expected: [0, 0, 255])
        let jpeg = try await engine.export([converted], action: .pages, jpeg: true)
        for i in 1...2 {
            let url = jpeg.appendingPathComponent("page-\(i).jpg")
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  CGImageSourceGetType(src) as String? == UTType.jpeg.identifier,
                  let raster = CGImageSourceCreateImageAtIndex(src, 0, nil)
            else { throw QError("Cannot reopen exported JPEG") }
            try check(raster.width == (i == 1 ? 2400 : 1200) && raster.height == (i == 1 ? 1200 : 2400),
                      "Landscape and portrait aspect ratios")
        }
        print("Multi-page TIFF → PDF → JPEG passed page order, rendered color and dimensions")
    }

    static func cameraJPEG(_ root: URL, _ engine: PaperEngine) async throws {
        let input = root.appendingPathComponent("rotated camera.jpg")
        let canvas = try bitmap(1200, 800)
        guard let data = canvas.data else { throw QError("Missing camera pixels") }
        arc4random_buf(data, canvas.bytesPerRow * canvas.height)
        canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 300, height: 800))
        canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 900, y: 0, width: 300, height: 800))
        guard let encoder = CGImageDestinationCreateWithURL(input as CFURL, UTType.jpeg.identifier as CFString, 1, nil),
              let image = canvas.makeImage() else { throw QError("Camera JPEG encoder") }
        let marker = "QUANT-CAMERA-METADATA-TEST"
        let options: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImageDestinationLossyCompressionQuality: 0.78,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFImageDescription: marker]
        ]
        CGImageDestinationAddImage(encoder, image, options as CFDictionary)
        try check(CGImageDestinationFinalize(encoder), "Camera fixture")
        let original = try Data(contentsOf: input)
        try check(original.range(of: Data(marker.utf8)) != nil, "Camera metadata fixture")
        let result = try await engine.export([input], action: .convert)
        let bytes = try Data(contentsOf: result)
        try check(bytes.range(of: Data(marker.utf8)) == nil, "Camera metadata leaked into PDF")
        try check(bytes.count < original.count + 128 * 1024, "JPEG expanded into a large bitmap stream")
        guard let document = PDFDocument(url: result), let page = document.page(at: 0) else {
            throw QError("Could not reopen camera PDF")
        }
        let bounds = page.bounds(for: .mediaBox)
        try check(abs(bounds.width / bounds.height - 2.0 / 3.0) < 0.001, "Portrait camera page")
        try checkPageColor(document, 0, expected: [255, 0, 0], row: 5)
        try checkPageColor(document, 0, expected: [0, 0, 255], row: 34)
        // Image I/O can preserve an entire second JPEG, including its EXIF.
        let pair = root.appendingPathComponent("two photos.jpg")
        try (original + original).write(to: pair)
        let first = try await engine.export([pair], action: .convert)
        try check(try Data(contentsOf: first).range(of: Data(marker.utf8)) == nil, "Extra JPEG data leaked")
        try check(PDFDocument(url: first)?.pageCount == 1, "Only the first photo belongs in the PDF")
        let truncated = root.appendingPathComponent("truncated.jpg")
        try original.dropLast(500).write(to: truncated)
        try await rejects(engine, [truncated], .convert, message: "incomplete")
        print("Camera JPEG retained orientation and compact size, removed metadata and rejected incomplete input")
    }

    static func tableLayout() throws {
        // Simulate column-first results from a tilted scan. The horizontal offset
        // between the first and last cells is greater than a line of text.
        func cell(_ text: String, _ x: CGFloat, _ y: CGFloat) -> PaperTableCell {
            PaperTableCell(text, box: CGRect(x: x, y: y + 0.06 * x, width: 0.15, height: 0.02), slope: 0.06)
        }
        let cells = [cell("Shelf", 0.1, 0.7), cell("A", 0.1, 0.66), cell("B", 0.1, 0.62),
                     cell("Qty", 0.8, 0.701), cell("7", 0.8, 0.621), cell("14", 0.8, 0.66)]
        try check(PaperTableCell.rows(cells) == "Shelf\tQty\nA\t14\nB\t7", "Tilted table row order")
        try check(PaperTableCell.rows([]).isEmpty, "Empty OCR page")
    }

    static func tableScan(_ root: URL, _ engine: PaperEngine) async throws {
        let url = root.appendingPathComponent("table.png")
        let canvas = try bitmap(1500, 900)
        canvas.setFillColor(CGColor.white)
        canvas.fill(CGRect(x: 0, y: 0, width: 1500, height: 900))
        canvas.setFillColor(CGColor.black)
        let samples = [["Rack", "Batch", "Count"], ["West", "4721", "328"], ["East", "6852", "459"],
                       ["North", "7359", "645"], ["South", "5463", "273"]]
        for (row, entries) in samples.enumerated() {
            for (col, entry) in entries.enumerated() {
                let label = NSAttributedString(string: entry, attributes: [.font: NSFont.systemFont(ofSize: 64)])
                canvas.textPosition = CGPoint(x: 100 + 490 * col, y: 760 - row * 150)
                CTLineDraw(CTLineCreateWithAttributedString(label), canvas)
            }
        }
        guard let image = canvas.makeImage(),
              let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw QError("Could not create the OCR table") }
        CGImageDestinationAddImage(writer, image, nil)
        try check(CGImageDestinationFinalize(writer), "Table scan fixture")
        let output = try await engine.export([url], action: .text, tableRows: true)
        let text = try String(contentsOf: output, encoding: .utf8)
        let matches = samples.dropFirst().filter { text.contains($0.joined(separator: "\t")) }.count
        try check(matches >= 3, "Missing OCR table entries — \(text)")
        print("Vision grouped \(matches) of 4 complete table rows")
    }

    // Both forms use the same field name, with visibly different checked and unchecked
    // appearances. The field tree must survive even when the form isn't the first input.
    static func form(_ url: URL, checked: Bool, signatureField: Bool = false) throws {
        func appearance(_ color: String) -> String {
            let stream = color + " rg 0 0 80 80 re f"
            return "<< /Type /XObject /Subtype /Form /BBox [0 0 80 80] /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream"
        }
        let value = checked ? "/Yes" : "/Off"
        let field = signatureField
            ? "/FT /Sig /T (Approval)"
            : "/FT /Btn /T (Flag) /V \(value) /AS \(value) /AP << /N << /Yes 5 0 R /Off 6 0 R >> >>"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
            "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << >> /Annots [4 0 R] >>",
            "<< /Type /Annot /Subtype /Widget /F 4 /Rect [60 60 140 140] \(field) /P 3 0 R >>",
            appearance("0 0 0"), appearance("1 1 1")
        ]
        var pdf = "%PDF-1.6\n"
        var offsets = ""
        for (i, object) in objects.enumerated() {
            offsets += String(format: "%010d 00000 n \n", pdf.utf8.count)
            pdf += "\(i + 1) 0 obj\n\(object)\nendobj\n"
        }
        let start = pdf.utf8.count
        pdf += "xref\n0 7\n0000000000 65535 f \n\(offsets)trailer\n<< /Size 7 /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n"
        try Data(pdf.utf8).write(to: url)
    }

    static func checkEditableForm(_ url: URL) throws {
        var form: CGPDFDictionaryRef?
        var fields: CGPDFArrayRef?
        var entry: CGPDFDictionaryRef?
        var value: UnsafePointer<CChar>?
        guard let pdf = PDFDocument(url: url), pdf.pageCount == 5,
              let catalog = pdf.documentRef?.catalog,
              CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form,
              CGPDFDictionaryGetArray(form, "Fields", &fields), let fields, CGPDFArrayGetCount(fields) == 1,
              CGPDFArrayGetDictionary(fields, 0, &entry), let entry,
              CGPDFDictionaryGetName(entry, "V", &value), let value, String(cString: value) == "Yes",
              let field = pdf.page(at: 2)?.annotations.first else { throw QError("Lost form catalog or widget") }
        try check(field.fieldName == "Flag" && field.widgetStringValue == "Yes", "Checked widget preserved")
        try checkPageColor(pdf, 2, expected: [0, 0, 0])
    }

    static func forms(_ root: URL, _ source: URL, _ engine: PaperEngine) async throws {
        let yes = root.appendingPathComponent("yes.pdf")
        let no = root.appendingPathComponent("no.pdf")
        let signature = root.appendingPathComponent("signature-field.pdf")
        try form(yes, checked: true)
        try form(no, checked: false)
        try form(signature, checked: false, signatureField: true)
        let original = try Data(contentsOf: yes)
        let combined = try await engine.export([source, yes, source], action: .merge)
        try checkEditableForm(combined)
        let compressed = try await engine.export([combined], action: .compress)
        try checkEditableForm(compressed)
        try await rejects(engine, [signature], .compress, message: "signature")
        try await rejects(engine, [no, signature], .merge, message: "signature", readOnlyForms: true)
        try await rejects(engine, [no, yes], .merge, message: "read-only")
        let frozen = try await engine.export([no, yes], action: .merge, readOnlyForms: true)
        var leftover: CGPDFDictionaryRef?
        guard let copy = PDFDocument(url: frozen), copy.pageCount == 2,
              let root = copy.documentRef?.catalog, !CGPDFDictionaryGetDictionary(root, "AcroForm", &leftover),
              copy.page(at: 0)?.annotations.isEmpty == true, copy.page(at: 1)?.annotations.isEmpty == true
        else { throw QError("Read-only copy still has editable form fields") }
        try checkPageColor(copy, 0, expected: [255, 255, 255])
        try checkPageColor(copy, 1, expected: [0, 0, 0])
        try check(try Data(contentsOf: yes) == original, "Form source unchanged")
        print("Form catalog and values after merge and compression, signature-field rejection and read-only copies passed")
    }

    static func main() async throws {
        let fm = FileManager.default
        let args = CommandLine.arguments.dropFirst()
        let scratch = args.first(where: { $0 != "--ocr" }) ?? fm.currentDirectoryPath
        let root = URL(fileURLWithPath: scratch, isDirectory: true)
            .appendingPathComponent("paper-test-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let output = root.appendingPathComponent("exports", isDirectory: true)
        UserDefaults.standard.setVolatileDomain(["outputDirectory": output.path], forName: UserDefaults.argumentDomain)
        try check(Q.outputDirectory.path == output.path, "Output must stay inside the scratch directory")

        let source = root.appendingPathComponent("Ž 100%d.PDF")
        try fixture(at: source)
        let original = try Data(contentsOf: source)
        let engine = PaperEngine()
        let text = try await engine.export([source], action: .text)
        let extracted = try String(contentsOf: text, encoding: .utf8)
        try check(extracted == "--- 1 ---\nInvoice 1764\n\n--- 2 ---\nInvoice 1765\n", "Text order")
        var savings = ""
        let small = try await engine.export([source], action: .compress) { savings = $0 }
        try check(try Data(contentsOf: small).count < original.count, "Size reduction")
        try check(savings.contains("→") && savings.contains("saved"), "Show compression savings")
        try check(PDFDocument(url: small)?.string?.contains("1765") == true, "Compression keeps text")

        let pages = try await engine.export([source], action: .pages)
        let first = pages.appendingPathComponent("page-1.png")
        try check(try fm.contentsOfDirectory(atPath: pages.path).count == 2, "Two page images")
        guard let stream = CGImageSourceCreateWithURL(first as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(stream, 0, nil) else { throw QError("Missing PNG") }
        try check(image.height == 2400 && image.width == 1846, "PNG dimensions")
        let scan = try await engine.export([first], action: .convert)
        try check(PDFDocument(url: scan)?.pageCount == 1, "Image to PDF")
        let merged = try await engine.export([source, first, small], action: .merge)
        let mergedPDF = PDFDocument(url: merged)
        try check(mergedPDF?.pageCount == 5 && mergedPDF?.page(at: 3)?.string?.contains("1764") == true,
                  "Mixed merge order")
        print("Embedded text order, smaller PDF with selectable text, PNG pages and mixed merge passed")
        try await images(root, engine)
        try await cameraJPEG(root, engine)
        try tableLayout()
        try await forms(root, source, engine)
        if args.contains("--ocr") {
            let start = ContinuousClock.now
            let recognized = try await engine.export([scan], action: .text, forceOCR: true)
            try check(try String(contentsOf: recognized, encoding: .utf8).contains("1764"), "Vision OCR")
            let fromImage = try await engine.export([first], action: .text)
            try check(try String(contentsOf: fromImage, encoding: .utf8).contains("1764"), "Image OCR")
            let mixed = try await engine.export([merged], action: .text)
            let contents = try String(contentsOf: mixed, encoding: .utf8)
            let third = contents.components(separatedBy: "--- 3 ---").last?.components(separatedBy: "--- 4 ---").first
            try check(contents.contains("--- 3 ---") && third?.contains("1764") == true, "Mixed PDF OCR fallback")
            try await tableScan(root, engine)
            print("Vision image, forced PDF OCR and mixed text/scan fallback passed in \(ContinuousClock.now - start)")
        }

        let word = root.appendingPathComponent("Office memo.docx")
        let sample = NSAttributedString(string: String(repeating: "Office memo\n", count: 100) + "Final line",
                                         attributes: [.font: NSFont.systemFont(ofSize: 15)])
        let data = try sample.data(from: NSRange(location: 0, length: sample.length),
                                   documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
        try data.write(to: word)
        let saved = try await engine.export([word], action: .convert)
        let memo = PDFDocument(url: saved)
        try check((memo?.pageCount ?? 0) > 1 && memo?.string?.contains("Final line") == true, "Word pagination")
        let breaks = NSAttributedString(string: "Page One\u{0c}Page Two\u{0c}Page Three")
        let manual = try breaks.data(from: NSRange(location: 0, length: breaks.length),
                                     documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
        let short = root.appendingPathComponent("Short.docx")
        try manual.write(to: short)
        let separated = try await engine.export([short], action: .convert)
        let booklet = PDFDocument(url: separated)
        try check(booklet?.pageCount == 3 && booklet?.page(at: 1)?.string?.contains("Page Two") == true,
                  "Explicit Word page breaks")
        let legacy = root.appendingPathComponent("Office memo.doc")
        try Data(#"{\rtf1\ansi Test memo\page Follow-up}"#.utf8).write(to: legacy)
        let oldMemo = try await engine.export([legacy], action: .convert)
        let oldPDF = PDFDocument(url: oldMemo)
        try check(oldPDF?.pageCount == 2 && oldPDF?.page(at: 0)?.string?.contains("Test memo") == true,
                  "Legacy RTF import and explicit page break")
        try check(PaperAction.available([word, source]) == [.merge], "Mixed Word and PDF selection")
        print("Automatic and explicit Word pagination and legacy RTF page break passed")

        let mislabeled = root.appendingPathComponent("document.png")
        try original.write(to: mislabeled)
        let corrupted = root.appendingPathComponent("truncated.pdf")
        try Data("%PDF-1.6\ninvalid\n%%EOF".utf8).write(to: corrupted)
        let locked = root.appendingPathComponent("locked.pdf")
        try check(PDFDocument(url: source)?.write(to: locked, withOptions: [
            .userPasswordOption: "fixture-password", .ownerPasswordOption: "fixture-owner"
        ]) == true, "Password fixture")
        try await rejects(engine, [source], .merge, message: "Choose files")
        try await rejects(engine, [mislabeled], .convert, message: "image")
        try await rejects(engine, [locked], .text, message: "locked")
        try await rejects(engine, [source, corrupted], .merge, message: "truncated.pdf")
        if Q.executable("soffice") == nil {
            let sheet = root.appendingPathComponent("sheet.xlsx")
            try await rejects(engine, [sheet], .convert, message: "LibreOffice")
        } else {
            let officeMerge = try await engine.export([short, legacy], action: .merge)
            let document = PDFDocument(url: officeMerge)
            try check(document?.pageCount == 5 && document?.page(at: 3)?.string?.contains("Test memo") == true,
                      "LibreOffice merge page order")
            let bytes = try Data(contentsOf: officeMerge)
            try check(bytes.range(of: Data("0000000000 00000 n ".utf8)) == nil,
                      "Office merge must not create dangling cross-reference entries")
            print("LibreOffice document merge passed page and cross-reference checks")
        }
        let before = try fm.contentsOfDirectory(atPath: output.path).sorted()
        let operation = Task {
            try await engine.export([source], action: .pages, jpeg: true) { detail in
                if detail.contains("Page 2 ") { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            _ = try await operation.value
            throw QError("Page export did not stop")
        } catch is CancellationError {}
        try check(try fm.contentsOfDirectory(atPath: output.path).sorted() == before, "No partial exports")
        try check(try Data(contentsOf: source) == original, "Original PDF unchanged")
        let retry = try await engine.export([source], action: .text)
        try check(retry != text && (try Data(contentsOf: retry)) == Data(contentsOf: text), "Retry after cancellation")
        print("Malformed, mislabeled and locked inputs, atomic cancellation and retry passed")
        print("Paper tests passed")
    }
}
