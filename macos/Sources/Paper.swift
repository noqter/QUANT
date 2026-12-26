import SwiftUI
import UniformTypeIdentifiers
import ImageIO
import PDFKit
import Quartz
@preconcurrency import Vision
import CoreText
import CoreImage

enum PaperAction: String, CaseIterable {
    case convert = "Convert to PDF"
    case pages = "Pages to images"
    case text = "Read text from a scan"
    case compress = "Make the PDF smaller"
    case merge = "Merge into one PDF"

    static let wordTypes: [String: NSAttributedString.DocumentType] = [
        "doc": .docFormat, "docx": .officeOpenXML, "odt": .openDocument, "rtf": .rtf
    ]
    static let needsOffice = ["xls", "xlsx", "ppt", "pptx", "ods", "odp"]
    static let office = wordTypes.keys.sorted() + needsOffice
    static let types: [UTType] = [.pdf, .image] + office.compactMap { UTType(filenameExtension: $0) }

    static func accepts(_ file: URL) -> Bool {
        let ext = file.pathExtension.lowercased()
        return file.isFileURL && !file.hasDirectoryPath && (ext == "pdf" || office.contains(ext)
            || UTType(filenameExtension: ext)?.conforms(to: .image) == true)
    }

    static func available(_ files: [URL]) -> [Self] {
        if files.isEmpty { return allCases }
        let extensions = Set(files.map { $0.pathExtension.lowercased() })
        var choices = [Self]()
        if !extensions.contains("pdf") { choices.append(.convert) }
        if extensions == ["pdf"] { choices.append(.pages) }
        if extensions.isDisjoint(with: office) { choices.append(.text) }
        if extensions == ["pdf"] { choices.append(.compress) }
        // Keep Merge selectable while individual files are being added in order.
        if extensions.contains("pdf") && extensions.count > 1 { choices.insert(.merge, at: 0) }
        else { choices.append(.merge) }
        return choices
    }

    var hint: String {
        switch self {
        case .convert: "Create a separate PDF for each file. Images are limited to 6,000 pixels on the long side. Animations use the first frame."
        case .pages: "Save each page as an image, 2,400 pixels on the long side. Each PDF gets its own folder."
        case .text: "Save a text file for each document. QUANT uses embedded text when available and reads scans with Apple Vision."
        case .compress: "Reduce image resolution and quality for screen viewing. Only smaller copies are saved."
        case .merge: "Choose at least two files and use the arrows to set their order. Merging can remove accessibility tags."
        }
    }

    func destination(for first: URL) throws -> URL {
        let stem = first.deletingPathExtension().lastPathComponent
        switch self {
        case .convert: return try Q.uniqueOutput(stem, ext: "pdf")
        case .pages: return try Q.uniqueOutput(stem + " - pages", ext: "")
        case .text: return try Q.uniqueOutput(stem + " - OCR", ext: "txt")
        case .compress: return try Q.uniqueOutput(stem + " - small", ext: "pdf")
        case .merge: return try Q.uniqueOutput(stem + " - merged", ext: "pdf")
        }
    }
}

struct PaperPanel: View {
    let id: String
    private enum ReadingMode: String {
        case automatic = "Automatic"
        case ocr = "OCR on every page"
        case table = "Table rows (OCR)"

        var hint: String {
            switch self {
            case .automatic: PaperAction.text.hint
            case .ocr: "Read the entire page with Apple Vision, including images alongside selectable text."
            case .table: "Read each scan from left to right with Apple Vision. Entries on a row are separated by tabs. Check for missing or merged cells."
            }
        }
    }

    @State private var files = [URL]()
    @State private var expanded = false
    @State private var action: PaperAction = .convert
    @State private var jpeg = false
    @State private var reading: ReadingMode = .automatic
    @State private var readOnlyForms = false
    @State private var job: Task<Void, Never>?
    @State private var status = ""
    @State private var errors = [String]()
    @State private var outputs = [URL]()
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button {
                            Q.pickFiles(PaperAction.types, multiple: true) { add($0) }
                        } label: {
                            Label(files.isEmpty ? "Choose files…" : "Add files…", systemImage: "plus")
                        }
                        if !files.isEmpty {
                            Text("\(files.count) selected").foregroundStyle(.secondary)
                            Spacer()
                            Button("Clear") { replaceFiles([]) }
                        }
                    }
                    if files.isEmpty {
                        Text("Drop PDFs, images, Word, Excel, PowerPoint or OpenDocument files here.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(files.prefix(expanded ? files.count : 5), id: \.self) { file in
                            sourceRow(file)
                        }
                        if files.count > 5 {
                            Button(expanded ? "Show fewer" : "Show all \(files.count) files") { expanded.toggle() }
                                .buttonStyle(.link)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(targeted ? Color.accentColor : .clear, lineWidth: 2))
            .dropDestination(for: URL.self) { urls, _ in
                guard job == nil else { return false }
                add(urls)
                return urls.contains(where: PaperAction.accepts)
            } isTargeted: { targeted = $0 }
            .disabled(job != nil)

            VStack(alignment: .leading, spacing: 10) {
                Picker("Action", selection: $action) {
                    ForEach(PaperAction.available(files), id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .onChange(of: action) {
                    readOnlyForms = false
                    resetResults()
                }
                if action == .pages {
                    Picker("Format", selection: $jpeg) {
                        Text("PNG").tag(false)
                        Text("JPEG").tag(true)
                    }
                    .pickerStyle(.segmented).frame(maxWidth: 240)
                }
                if action == .text {
                    Picker("Reading mode", selection: $reading) {
                        Text(ReadingMode.automatic.rawValue).tag(ReadingMode.automatic)
                        if files.contains(where: { $0.pathExtension.lowercased() == "pdf" }) {
                            Text(ReadingMode.ocr.rawValue).tag(ReadingMode.ocr)
                        }
                        Text(ReadingMode.table.rawValue).tag(ReadingMode.table)
                    }
                }
                if action == .merge && files.contains(where: { $0.pathExtension.lowercased() == "pdf" }) {
                    Toggle("Make PDF forms read-only", isOn: $readOnlyForms)
                    if readOnlyForms {
                        Text("Fields and annotations in form documents become permanent in the merged copy.")
                            .foregroundStyle(.secondary)
                    }
                }
                Text(action == .text ? reading.hint : action.hint)
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if files.contains(where: { PaperAction.office.contains($0.pathExtension.lowercased()) }),
                   Q.executable("soffice") == nil {
                    if files.contains(where: { PaperAction.needsOffice.contains($0.pathExtension.lowercased()) }) {
                        Label("Spreadsheets and presentations require LibreOffice in Applications.",
                              systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    if files.contains(where: { PaperAction.wordTypes[$0.pathExtension.lowercased()] != nil }) {
                        Label("Word, RTF and ODT use a simple text layout. Install LibreOffice for pictures, tables and complex formatting.",
                              systemImage: "info.circle").foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(job != nil)

            HStack(spacing: 12) {
                if let job {
                    ProgressView().controlSize(.small)
                    Text(status).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") {
                        status = "Cancelling…"
                        job.cancel()
                    }.disabled(job.isCancelled)
                } else {
                    Button(action.rawValue) { start() }
                        .buttonStyle(.borderedProminent)
                        .disabled(files.isEmpty || (action == .merge && files.count < 2))
                    if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
                }
            }
            ForEach(errors.indices, id: \.self) { index in
                Label(errors[index], systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).textSelection(.enabled)
            }
            ForEach(outputs, id: \.self) { url in ResultFile(url: url) }
        }
        .onChange(of: [jpeg, readOnlyForms]) { resetResults() }
        .onChange(of: reading) { resetResults() }
        .onDisappear { job?.cancel() }
    }

    private func sourceRow(_ file: URL) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc").foregroundStyle(.secondary)
            Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle).help(file.path)
            Spacer(minLength: 4)
            if action == .merge, let i = files.firstIndex(of: file) {
                Button { move(i, by: -1) } label: { Image(systemName: "chevron.up") }
                    .disabled(i == 0).accessibilityLabel("Move \(file.lastPathComponent) up")
                Button { move(i, by: 1) } label: { Image(systemName: "chevron.down") }
                    .disabled(i + 1 == files.count).accessibilityLabel("Move \(file.lastPathComponent) down")
            }
            Button { replaceFiles(files.filter { $0 != file }) } label: { Image(systemName: "xmark.circle") }
                .accessibilityLabel("Remove \(file.lastPathComponent)")
        }
        .buttonStyle(.borderless)
    }

    private func move(_ index: Int, by offset: Int) {
        guard files.indices.contains(index), files.indices.contains(index + offset) else { return }
        files.swapAt(index, index + offset)
        resetResults()
    }

    private func resetResults() {
        outputs.removeAll()
        errors.removeAll()
        status = ""
    }

    private func add(_ urls: [URL]) {
        guard job == nil, !urls.isEmpty else { return }
        var seen = Set(files)
        let accepted = urls.filter { PaperAction.accepts($0) && seen.insert($0).inserted }
        if !accepted.isEmpty { replaceFiles(files + accepted) }
        if urls.contains(where: { !PaperAction.accepts($0) }) {
            errors.append("Skipped unsupported items. Choose documents or images.")
        }
    }

    private func replaceFiles(_ newFiles: [URL]) {
        resetResults()
        readOnlyForms = false
        files = newFiles
        if reading == .ocr && !files.contains(where: { $0.pathExtension.lowercased() == "pdf" }) {
            reading = .automatic
        }
        if files.count <= 5 { expanded = false }
        let choices = PaperAction.available(files)
        if files.isEmpty || !choices.contains(action) { action = choices.first ?? .convert }
    }

    private func start() {
        guard job == nil, !files.isEmpty else { return }
        resetResults()
        let batches = action == .merge ? [files] : files.map { [$0] }
        let engine = PaperEngine()
        job = Task {
            defer { job = nil }
            for (index, batch) in batches.enumerated() {
                guard let first = batch.first, !Task.isCancelled else { break }
                let prefix = batches.count > 1 ? "\(index + 1) of \(batches.count) · " : ""
                status = prefix + first.lastPathComponent
                do {
                    let result = try await engine.export(batch, action: action, jpeg: jpeg, forceOCR: reading == .ocr,
                                                         readOnlyForms: readOnlyForms, tableRows: reading == .table) {
                        if !Task.isCancelled { status = prefix + $0 }
                    }
                    outputs.append(result)
                } catch {
                    if Task.isCancelled { break }
                    let name = action == .merge ? "" : first.lastPathComponent + " — "
                    errors.append(name + error.localizedDescription)
                }
            }
            if Task.isCancelled { status = "Cancelled" }
            else if batches.count > 1 { status = "\(outputs.count) of \(batches.count) saved" }
            else if action != .compress || outputs.isEmpty { status = "" }
        }
    }
}

// One actor per batch keeps synchronous PDFKit, Image I/O and Vision work off the UI thread.
actor PaperEngine {
    typealias Progress = @MainActor @Sendable (String) -> Void
    private let fm = FileManager.default

    /// A failed or cancelled job never publishes an incomplete PDF or partial folder of pages.
    func export(_ files: [URL], action: PaperAction, jpeg: Bool = false, forceOCR: Bool = false,
                readOnlyForms: Bool = false, tableRows: Bool = false, progress: Progress = { _ in }) async throws -> URL {
        try Task.checkCancellation()
        guard let first = files.first, files.allSatisfy(PaperAction.accepts),
              PaperAction.available(files).contains(action), action == .merge ? files.count > 1 : files.count == 1 else {
            throw QError("Choose files that support this action.")
        }
        let destination = try action.destination(for: first)
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".paper-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let result = stage.appendingPathComponent("result.pdf")
        let finished: URL
        var savings: String?
        switch action {
        case .convert:
            finished = try await convert(first, in: stage)
        case .merge:
            var merged = PDFDocument()
            var hasInteractiveForm = false
            // Quartz can leave zero-offset cross-reference entries when writing
            // imported Office resources. Its linearizer reindexes those objects.
            var linearize = files.contains { PaperAction.office.contains($0.pathExtension.lowercased()) }
                && Q.executable("soffice") != nil
            for (index, input) in files.enumerated() {
                try Task.checkCancellation()
                await progress("\(index + 1) of \(files.count) · \(input.lastPathComponent)")
                try Task.checkCancellation()
                let url = input.pathExtension.lowercased() == "pdf" ? input : try await convert(input, in: stage, forMerge: true)
                var document = try open(url)
                if linearize, let catalog = document.documentRef?.catalog {
                    // Reindexing pre-existing structure trees can redirect tag references.
                    var tree: CGPDFDictionaryRef?
                    if CGPDFDictionaryGetDictionary(catalog, "StructTreeRoot", &tree) { linearize = false }
                }
                if try inspectForRewrite(document, name: input.lastPathComponent) {
                    if !readOnlyForms {
                        // PDFKit copies widget appearances between documents, but the
                        // AcroForm field tree belongs to the original document catalog.
                        guard !hasInteractiveForm else {
                            throw QError("To merge multiple forms, select “Make PDF forms read-only”.")
                        }
                        try insertPages(merged, into: document, at: 0)
                        merged = document
                        hasInteractiveForm = true
                        continue
                    }
                    let copy = stage.appendingPathComponent("form-\(index).pdf")
                    try write(document, to: copy, options: [.burnInAnnotationsOption: true])
                    document = try open(copy)
                    guard try !inspectForRewrite(document, name: input.lastPathComponent) else {
                        throw QError("Could not create a read-only copy of \(input.lastPathComponent).")
                    }
                }
                try insertPages(document, into: merged, at: merged.pageCount)
            }
            let key = PDFDocumentWriteOption(rawValue: kCGPDFContextCreateLinearizedPDF as String)
            try write(merged, to: result, options: linearize ? [key: true] : [:])
            finished = result
        case .compress:
            let document = try open(first)
            _ = try inspectForRewrite(document, name: first.lastPathComponent)
            let filterURL = URL(fileURLWithPath: "/System/Library/Filters/Reduce File Size.qfilter")
            let options: [PDFDocumentWriteOption: Any]
            if let filter = QuartzFilter(url: filterURL) {
                options = [PDFDocumentWriteOption(rawValue: "QuartzFilter"): filter]
            } else {
                options = [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true]
            }
            try write(document, to: result, options: options)
            let size = try first.resourceValues(forKeys: [.fileSizeKey]).fileSize
            let reduced = try result.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard let size, let reduced, reduced < size else {
                throw QError("Compression did not reduce the file size. No copy was saved.")
            }
            let originalSize = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            let newSize = ByteCountFormatter.string(fromByteCount: Int64(reduced), countStyle: .file)
            let saved = ByteCountFormatter.string(fromByteCount: Int64(size - reduced), countStyle: .file)
            savings = "\(originalSize) → \(newSize) · \(saved) saved"
            finished = result
        case .text, .pages:
            finished = try await extract(first, in: stage, images: action == .pages, jpeg: jpeg,
                                         forceOCR: forceOCR || tableRows, tableRows: tableRows, progress: progress)
        }
        try Task.checkCancellation()
        try fm.moveItem(at: finished, to: destination)
        if let savings { await progress(savings) }
        return destination
    }

    private func open(_ url: URL) throws -> PDFDocument {
        guard let pdf = PDFDocument(url: url), !pdf.isLocked, pdf.pageCount > 0 else {
            throw QError("Cannot open \(url.lastPathComponent). It may be locked, empty or damaged.")
        }
        guard pdf.allowsCopying else { throw QError("This PDF does not allow content to be copied.") }
        return pdf
    }

    private func inspectForRewrite(_ pdf: PDFDocument, name: String) throws -> Bool {
        guard !pdf.isEncrypted else { throw QError("Choose an unencrypted PDF for this action.") }
        var hasFields = false
        for i in 0..<pdf.pageCount {
            try Task.checkCancellation()
            guard let page = pdf.page(at: i) else { throw QError("Cannot read page \(i + 1) of \(name).") }
            for annotation in page.annotations {
                if annotation.widgetFieldType == .signature {
                    throw QError("Rewriting \(name) could invalidate a signature.")
                }
                if annotation.type == "Widget" || annotation.type == PDFAnnotationSubtype.widget.rawValue {
                    hasFields = true
                }
            }
        }
        return hasFields
    }

    private func insertPages(_ source: PDFDocument, into target: PDFDocument, at position: Int) throws {
        for i in 0..<source.pageCount {
            try Task.checkCancellation()
            guard let page = source.page(at: i)?.copy() as? PDFPage else {
                throw QError("Could not copy page \(i + 1).")
            }
            target.insert(page, at: position + i)
        }
    }

    private func write(_ pdf: PDFDocument, to url: URL, options: [PDFDocumentWriteOption: Any] = [:]) throws {
        try Task.checkCancellation()
        guard pdf.pageCount > 0, pdf.write(to: url, withOptions: options),
              PDFDocument(url: url)?.pageCount == pdf.pageCount else {
            throw QError("Could not save all PDF pages. Check free disk space.")
        }
    }

    private func convert(_ file: URL, in stage: URL, forMerge: Bool = false) async throws -> URL {
        let folder = stage.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let ext = file.pathExtension.lowercased()
        if PaperAction.office.contains(ext) {
            guard Q.executable("soffice") != nil else {
                guard let type = PaperAction.wordTypes[ext] else {
                    throw QError("Install LibreOffice in Applications to convert spreadsheets and presentations.")
                }
                return try simpleDocument(file, type: type, in: folder)
            }
            // An isolated profile prevents an open LibreOffice window from taking over the job.
            let profile = folder.appendingPathComponent("profile", isDirectory: true)
            var format = "pdf"
            if forMerge {
                // PDFKit cannot combine independent Office tag trees reliably. Avoid
                // dangling ParentTree links in the merge, leaving standalone exports tagged.
                let filter: String
                switch ext {
                case "xls", "xlsx", "ods": filter = "calc"
                case "ppt", "pptx", "odp": filter = "impress"
                default: filter = "writer"
                }
                format = #"pdf:\#(filter)_pdf_Export:{"UseTaggedPDF":{"type":"boolean","value":"false"}}"#
            }
            _ = try await Q.run("soffice", [
                "-env:UserInstallation=" + profile.absoluteString, "--headless", "--norestore",
                "--convert-to", format, "--outdir", folder.path, file.path
            ])
            let converted = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            guard let output = converted.first(where: { $0.pathExtension.lowercased() == "pdf" }),
                  let document = PDFDocument(url: output), document.pageCount > 0 else {
                throw QError("LibreOffice could not convert \(file.lastPathComponent).")
            }
            return output
        }
        let output = folder.appendingPathComponent("image.pdf")
        let source = try PaperImages(file)
        guard let context = CGContext(output as CFURL, mediaBox: nil, nil) else {
            throw QError("Could not create an image PDF.")
        }
        for index in 0..<source.count {
            try Task.checkCancellation()
            try autoreleasepool {
                let (image, transform) = try source.pdfImage(index)
                let original = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                let oriented = original.applying(transform)
                let scale = min(1, 842 / max(oriented.width, oriented.height))
                var box = CGRect(x: 0, y: 0, width: oriented.width * scale, height: oriented.height * scale)
                let bounds = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
                context.beginPDFPage([kCGPDFContextMediaBox: bounds] as CFDictionary)
                context.scaleBy(x: scale, y: scale)
                context.concatenate(transform)
                context.draw(image, in: original)
                context.endPDFPage()
            }
        }
        context.closePDF()
        guard PDFDocument(url: output)?.pageCount == source.count else {
            throw QError("Could not save all image pages.")
        }
        return output
    }

    // TextEdit's importers preserve basic font runs. Use Core Text pagination without
    // starting a print job or relying on a configured printer.
    private func simpleDocument(_ file: URL, type: NSAttributedString.DocumentType, in folder: URL) throws -> URL {
        var attributes: NSDictionary?
        let data = try Data(contentsOf: file)
        // Older exporters sometimes give RTF documents a .doc extension.
        let format = type == .docFormat && data.starts(with: "{\\rtf".utf8) ? .rtf : type
        let text = try NSAttributedString(data: data, options: [.documentType: format],
                                          documentAttributes: &attributes)
        let ignored = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{fffc}"))
        guard !text.string.trimmingCharacters(in: ignored).isEmpty else {
            throw QError("No text could be imported. Try converting with LibreOffice installed.")
        }
        typealias Key = NSAttributedString.DocumentAttributeKey
        let size = (attributes?[Key.paperSize] as? NSValue)?.sizeValue ?? CGSize(width: 612, height: 792)
        guard (72...14400).contains(size.width), (72...14400).contains(size.height) else {
            throw QError("This document has an unsupported page size.")
        }
        func margin(_ key: Key, limit: CGFloat) -> CGFloat {
            let value = (attributes?[key] as? NSNumber)?.doubleValue ?? 54
            return (0...limit).contains(value) ? value : min(54, limit)
        }
        let left = margin(.leftMargin, limit: size.width / 3)
        let bottom = margin(.bottomMargin, limit: size.height / 3)
        let body = CGRect(x: left, y: bottom,
                          width: size.width - left - margin(.rightMargin, limit: size.width / 3),
                          height: size.height - bottom - margin(.topMargin, limit: size.height / 3))
        var box = CGRect(origin: .zero, size: size)
        let output = folder.appendingPathComponent("document.pdf")
        guard let context = CGContext(output as CFURL, mediaBox: &box, nil) else {
            throw QError("Could not create the document PDF.")
        }
        let framesetter = CTFramesetterCreateWithAttributedString(text)
        let path = CGPath(rect: body, transform: nil)
        // The Word and RTF importers emit form feeds for explicit page breaks.
        // A single unbounded Core Text frame would treat them as ordinary line breaks.
        let contents = text.string as NSString
        var index = 0
        var count = 0
        while true {
            let search = NSRange(location: index, length: text.length - index)
            let next = contents.range(of: "\u{0c}", options: .literal, range: search)
            let end = next.location == NSNotFound ? text.length : next.location
            repeat {
                try Task.checkCancellation()
                context.beginPDFPage(nil)
                if index < end {
                    let range = CFRange(location: index, length: end - index)
                    let frame = CTFramesetterCreateFrame(framesetter, range, path, nil)
                    let length = CTFrameGetVisibleStringRange(frame).length
                    guard length > 0 else { throw QError("This layout needs LibreOffice.") }
                    context.textMatrix = .identity
                    CTFrameDraw(frame, context)
                    index += length
                }
                context.endPDFPage()
                count += 1
            } while index < end
            guard end < text.length else { break }
            index = end + 1
        }
        context.closePDF()
        guard PDFDocument(url: output)?.pageCount == count else { throw QError("Could not save all text pages.") }
        return output
    }

    private func extract(_ file: URL, in folder: URL, images: Bool, jpeg: Bool,
                         forceOCR: Bool, tableRows: Bool, progress: Progress) async throws -> URL {
        let output = folder.appendingPathComponent(images ? "pages" : "text.txt")
        if images { try fm.createDirectory(at: output, withIntermediateDirectories: false) }
        let document = file.pathExtension.lowercased() == "pdf" ? try open(file) : nil
        let source = document == nil ? try PaperImages(file) : nil
        let count = document?.pageCount ?? source?.count ?? 0
        var pages = [String]()
        for index in 0..<count {
            try Task.checkCancellation()
            await progress("Page \(index + 1) of \(count) · \(file.lastPathComponent)")
            try Task.checkCancellation()
            let scan: CGImage? = try autoreleasepool {
                let image: CGImage
                if let source {
                    image = try source.image(index, limit: 3000)
                } else if let page = document?.page(at: index) {
                    if !images, !forceOCR, let text = page.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !text.isEmpty {
                        pages.append(text)
                        return nil
                    }
                    image = try render(page)
                } else {
                    throw QError("Could not read page \(index + 1).")
                }
                if images {
                    let number = String(format: "%0*d", String(count).count, index + 1)
                    let url = output.appendingPathComponent("page-" + number + (jpeg ? ".jpg" : ".png"))
                    let type = jpeg ? UTType.jpeg : .png
                    guard let writer = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
                        throw QError("Could not create a page image.")
                    }
                    let options: [CFString: Any] = jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.92] : [:]
                    CGImageDestinationAddImage(writer, image, options as CFDictionary)
                    guard CGImageDestinationFinalize(writer) else { throw QError("Could not save page \(index + 1).") }
                } else {
                    return image
                }
                return nil
            }
            if let scan { pages.append(try await recognize(scan, tableRows: tableRows)) }
        }
        if !images {
            guard pages.contains(where: { !$0.isEmpty }) else { throw QError("No readable text was found.") }
            let text = pages.enumerated().map { "--- \($0.offset + 1) ---\n\($0.element)\n" }.joined(separator: "\n")
            try text.write(to: output, atomically: true, encoding: .utf8)
        }
        return output
    }

    // Vision may finish loading its model long after cancel() returns. Keep that
    // work serial and separate from the task owning the staging directory.
    private static let recognitionQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "QUANT.Paper.OCR"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    private func recognize(_ image: CGImage, tableRows: Bool) async throws -> String {
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        // Once enqueued, only cancel() may access the request outside its operation.
        let result = AsyncThrowingStream<String, Error> { continuation in
            let operation = BlockOperation {
                do {
                    let text = try autoreleasepool {
                        try VNImageRequestHandler(cgImage: image).perform([request])
                        let observations = request.results ?? []
                        if tableRows { return PaperTableCell.rows(observations.compactMap(PaperTableCell.init)) }
                        return observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
                    }
                    continuation.yield(text)
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { reason in
                if case .cancelled = reason {
                    operation.cancel()
                    request.cancel()
                }
            }
            Self.recognitionQueue.addOperation(operation)
        }
        var iterator = result.makeAsyncIterator()
        guard let text = try await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return text
    }

    private func render(_ page: PDFPage) throws -> CGImage {
        // PDFPage.draw applies crop offsets, rotation and annotation appearances itself.
        let bounds = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox))
        let scale = 2400 / max(bounds.width, bounds.height)
        guard bounds.width > 0, bounds.height > 0, bounds.width.isFinite, bounds.height.isFinite,
              scale.isFinite else { throw QError("This page has invalid dimensions.") }
        let width = max(1, Int((bounds.width * scale).rounded()))
        let height = max(1, Int((bounds.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw QError("Could not create a page image.") }
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: context)
        guard let rendered = context.makeImage() else { throw QError("Could not render a page.") }
        return rendered
    }
}

// Vision can return a table column by column. Only reorder observations when
// the user selects table mode, since column order is often correct for prose.
struct PaperTableCell {
    let text: String
    let box: CGRect
    let slope: CGFloat

    init(_ text: String, box: CGRect, slope: CGFloat = 0) {
        self.text = text
        self.box = box
        self.slope = slope
    }

    init?(_ observation: VNRecognizedTextObservation) {
        guard let value = observation.topCandidates(1).first?.string else { return nil }
        let a = observation.bottomLeft, b = observation.bottomRight
        self.init(value, box: observation.boundingBox, slope: (b.y - a.y) / max(0.001, b.x - a.x))
    }

    static func rows(_ cells: [Self]) -> String {
        // Use longer words to estimate the tilt of a photographed sheet.
        let slopes = cells.filter { $0.box.width > 2 * $0.box.height }.map(\.slope).sorted()
        let tilt = slopes.isEmpty ? 0 : slopes[slopes.count / 2]
        func baseline(_ cell: Self) -> CGFloat { cell.box.midY - tilt * cell.box.midX }
        var rows = [[Self]]()
        for cell in cells.sorted(by: { baseline($0) > baseline($1) }) {
            if let first = rows.last?.first,
               baseline(first) - baseline(cell) < 0.6 * min(first.box.height, cell.box.height) {
                rows[rows.count - 1].append(cell)
            } else {
                rows.append([cell])
            }
        }
        return rows.map { row in
            row.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: "\t")
        }.joined(separator: "\n")
    }
}

private struct PaperImages {
    let source: CGImageSource
    let count: Int
    let type: UTType

    init(_ url: URL) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else {
            throw QError("Cannot read \(url.lastPathComponent) as an image.")
        }
        // Image I/O also opens PDF data, exposing only a rasterized first page.
        guard let identifier = CGImageSourceGetType(source) as String?, let type = UTType(identifier),
              type.conforms(to: .image) else {
            throw QError("\(url.lastPathComponent) is not an image. Check its file extension.")
        }
        self.source = source
        self.type = type
        count = type == .tiff ? CGImageSourceGetCount(source) : 1
    }

    func pdfImage(_ index: Int) throws -> (CGImage, CGAffineTransform) {
        // A decoded photo becomes a much larger Flate stream in a PDF. Let Quartz
        // embed its original JPEG samples, with camera metadata removed first.
        if type == .jpeg,
           let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int,
           max(width, height) <= 6000, let image = try cleanJPEG() {
            let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
            let transform = (2...8).contains(orientation)
                ? CIImage(cgImage: image).orientationTransform(forExifOrientation: orientation) : .identity
            return (image, transform)
        }
        return (try image(index, limit: 6000), .identity)
    }

    private func cleanJPEG() throws -> CGImage? {
        let data = NSMutableData()
        let options: [CFString: Any] = [
            kCGImageDestinationMetadata: CGImageMetadataCreateMutable(),
            kCGImageMetadataShouldExcludeGPS: true,
            kCGImageMetadataShouldExcludeXMP: true,
            kCGImageDestinationEmbedThumbnail: false
        ]
        guard let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil),
              CGImageDestinationCopyImageSource(writer, source, options as CFDictionary, nil) else { return nil }
        // Image I/O can copy a truncated JPEG or retain a second, unsanitized
        // image after the first frame. Decode ambiguous files before embedding.
        let bytes = data as Data
        guard let end = bytes.range(of: Data([0xff, 0xd9])) else {
            throw QError("This JPEG is incomplete. Choose an intact copy.")
        }
        guard end.upperBound == bytes.endIndex else { return nil }
        guard let clean = CGImageSourceCreateWithData(data, nil),
              let image = CGImageSourceCreateImageAtIndex(clean, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
              image.colorSpace?.model == .rgb || image.colorSpace?.model == .monochrome else { return nil }
        return image
    }

    func image(_ index: Int, limit: Int) throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limit
        ]
        let frame = count == 1 ? CGImageSourceGetPrimaryImageIndex(source) : index
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, frame, options as CFDictionary) else {
            throw QError("Could not decode the image.")
        }
        return image
    }
}
