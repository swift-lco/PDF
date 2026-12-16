import Arguments
import Foundation
import PDFApple
import PDFCore

// MARK: info

enum InfoCommand: BoundArgumentCommand {
    typealias Options = InfoOptions

    static let name = "info"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("Size, fingerprint, page count and per-page size and line counts."),
            try params(Options.self),
        ]
    }

    static func run(
        _ options: InfoOptions,
        invocation: ParsedInvocation
    ) async throws {
        let input = try PDFInput(options.file)
        let document = try input.snapshot(recognition: options.ocr)
        let pages = document.pages.map { page in
            let lines = document.lines(onPage: page.index)
            return InfoReport.Page(
                page: page.index + 1,
                width: page.bounds.width,
                height: page.bounds.height,
                nativeLines: lines.filter { $0.origin == .native }.count,
                recognizedLines: options.ocr ? lines.filter { $0.origin == .recognition }.count : nil,
                hasNativeText: page.textSnapshots.contains { $0.id == "native" }
            )
        }
        let report = InfoReport(
            file: input.url.path,
            byteCount: document.source.byteCount,
            fingerprint: document.source.fingerprint.description,
            pageCount: document.pages.count,
            pages: pages
        )
        if options.json {
            try PDFCLI.printJSON(report)
            return
        }
        print("file         \(report.file)")
        print("size         \(PDFCLI.size(report.byteCount)) (\(report.byteCount) bytes)")
        print("fingerprint  \(report.fingerprint)")
        print("pages        \(report.pageCount)")
        let withoutText = pages.filter { !$0.hasNativeText }.map { $0.page - 1 }
        if !withoutText.isEmpty {
            print("no text      pages \(PDFCLI.pageList(withoutText)) (scanned? try --ocr)")
        }
        print("")
        for page in pages {
            var line = "page \(page.page)".padding(toLength: 9, withPad: " ", startingAt: 0)
                + "\(PDFCLI.points(page.width)) x \(PDFCLI.points(page.height)) pt".padding(toLength: 20, withPad: " ", startingAt: 0)
                + "\(page.nativeLines) lines"
            if let recognized = page.recognizedLines {
                line += ", \(recognized) OCR"
            }
            print(line)
        }
    }
}

struct InfoReport: Encodable {
    struct Page: Encodable {
        let page: Int
        let width: Double
        let height: Double
        let nativeLines: Int
        let recognizedLines: Int?
        let hasNativeText: Bool
    }

    let file: String
    let byteCount: Int
    let fingerprint: String
    let pageCount: Int
    let pages: [Page]
}

struct InfoOptions: Sendable, ArgumentGroup {
    @Arg("file", help: "The PDF.", default: "")
    var file: String

    @Flag("ocr", help: "Also run Vision OCR and count recognized lines.")
    var ocr: Bool

    @Flag("json", help: "Print JSON.")
    var json: Bool

    init() {}
}

// MARK: text

enum TextCommand: BoundArgumentCommand {
    typealias Options = TextOptions

    static let name = "text"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("Print page text: the native text layer, or Vision OCR with --source ocr."),
            try params(Options.self),
        ]
    }

    static func run(
        _ options: TextOptions,
        invocation: ParsedInvocation
    ) async throws {
        let layer = try PDFTextLayer.parse(options.source, allowBoth: false)
        let input = try PDFInput(options.file)
        let document = try input.snapshot(recognition: layer.needsRecognition)
        let indices = try PDFCLI.pages(options.pages, count: document.pages.count)
        let pages = indices.map { index in
            TextReport.Page(
                page: index + 1,
                text: document.pages[index].textSnapshots.first { $0.id == layer.snapshotID }?.text ?? ""
            )
        }
        if options.json {
            try PDFCLI.printJSON(TextReport(source: layer.rawValue, pages: pages))
            return
        }
        let headers = pages.count > 1 && !options.plain
        for (ordinal, page) in pages.enumerated() {
            if headers {
                print("\(ordinal == 0 ? "" : "\n")── page \(page.page) ──")
            } else if ordinal > 0 {
                print("\u{0C}", terminator: "")
            }
            print(page.text)
        }
        let empty = pages.filter { $0.text.isEmpty }.map { $0.page - 1 }
        if !empty.isEmpty, layer == .native {
            PDFCLI.note("pdf: no native text on page \(PDFCLI.pageList(empty)); try --source ocr")
        }
    }
}

struct TextReport: Encodable {
    struct Page: Encodable {
        let page: Int
        let text: String
    }

    let source: String
    let pages: [Page]
}

struct TextOptions: Sendable, ArgumentGroup {
    @Arg("file", help: "The PDF.", default: "")
    var file: String

    @Opt("pages", short: "p", help: "Pages to print, e.g. 3, 1-4, 2- or 1,3; all when absent.")
    var pages: String?

    @Opt("source", short: "s", default: "native", help: "native (the text layer) or ocr (Vision).")
    var source: String

    @Flag("plain", help: "No page headers; pages are separated by a form feed.")
    var plain: Bool

    @Flag("json", help: "Print JSON.")
    var json: Bool

    init() {}
}

// MARK: search

enum SearchCommand: BoundArgumentCommand {
    typealias Options = SearchOptions

    static let name = "search"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("Find a literal string in page text; prints each match with its page, UTF-16 offset and context."),
            try params(Options.self),
        ]
    }

    static func run(
        _ options: SearchOptions,
        invocation: ParsedInvocation
    ) async throws {
        let query = options.query
        guard !query.isEmpty else {
            throw PDFCLIError.missing("Give a search string: pdf search <file> <query>.")
        }
        let layer = try PDFTextLayer.parse(options.source, allowBoth: false)
        let input = try PDFInput(options.file)
        let document = try input.snapshot(recognition: layer.needsRecognition)
        let indices = try PDFCLI.pages(options.pages, count: document.pages.count)
        let compare: NSString.CompareOptions = options.caseSensitive ? [] : [.caseInsensitive]
        let radius = max(0, options.context)

        var total = 0
        var matches: [SearchReport.Match] = []
        for index in indices {
            guard let snapshot = document.pages[index].textSnapshots.first(where: { $0.id == layer.snapshotID }) else {
                continue
            }
            let text = snapshot.text as NSString
            var position = 0
            while position < text.length {
                let found = text.range(of: query, options: compare, range: NSRange(location: position, length: text.length - position))
                guard found.location != NSNotFound else { break }
                total += 1
                if matches.count < options.limit {
                    let before = NSRange(location: max(0, found.location - radius), length: min(radius, found.location))
                    let afterStart = found.location + found.length
                    let after = NSRange(location: afterStart, length: min(radius, text.length - afterStart))
                    matches.append(SearchReport.Match(
                        page: index + 1,
                        startUTF16: found.location,
                        endUTF16: afterStart,
                        text: text.substring(with: found),
                        before: Self.flatten(text.substring(with: before)),
                        after: Self.flatten(text.substring(with: after))
                    ))
                }
                position = found.location + max(found.length, 1)
            }
        }

        if options.json {
            try PDFCLI.printJSON(SearchReport(
                fingerprint: document.source.fingerprint.description,
                source: layer.rawValue,
                totalMatches: total,
                matches: matches
            ))
            return
        }
        for match in matches {
            print("p\(match.page):\(match.startUTF16)".padding(toLength: 12, withPad: " ", startingAt: 0)
                + "\(match.before)[\(match.text)]\(match.after)")
        }
        let shown = matches.count < total ? " (showing \(matches.count); raise --limit)" : ""
        PDFCLI.note("\(total) match\(total == 1 ? "" : "es")\(shown)")
    }

    private static func flatten(
        _ text: String
    ) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}

struct SearchReport: Encodable {
    struct Match: Encodable {
        let page: Int
        let startUTF16: Int
        let endUTF16: Int
        let text: String
        let before: String
        let after: String
    }

    let fingerprint: String
    let source: String
    let totalMatches: Int
    let matches: [Match]
}

struct SearchOptions: Sendable, ArgumentGroup {
    @Arg("file", help: "The PDF.", default: "")
    var file: String

    @Arg("query", help: "The literal text to find.", default: "")
    var query: String

    @Opt("pages", short: "p", help: "Pages to search; all when absent.")
    var pages: String?

    @Opt("source", short: "s", default: "native", help: "native (the text layer) or ocr (Vision).")
    var source: String

    @Flag("case-sensitive", short: "c", help: "Match case; case-insensitive by default.")
    var caseSensitive: Bool

    @Opt("limit", short: "n", default: 50, help: "Matches to show.")
    var limit: Int

    @Opt("context", default: 40, help: "UTF-16 units of context on each side.")
    var context: Int

    @Flag("json", help: "Print JSON.")
    var json: Bool

    init() {}
}

// MARK: lines

enum LinesCommand: BoundArgumentCommand {
    typealias Options = LinesOptions

    static let name = "lines"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("List text lines with their bounding boxes (x, y, width, height in PDF points), optionally only those intersecting --region."),
            try params(Options.self),
        ]
    }

    static func run(
        _ options: LinesOptions,
        invocation: ParsedInvocation
    ) async throws {
        let layer = try PDFTextLayer.parse(options.source, allowBoth: true)
        let input = try PDFInput(options.file)
        let document = try input.snapshot(recognition: layer.needsRecognition)
        let indices = try PDFCLI.pages(options.pages, count: document.pages.count)
        if options.region != nil, indices.count != 1 {
            throw PDFCLIError.missing("--region needs exactly one page: add --pages N.")
        }

        var lines: [LinesReport.Line] = []
        for index in indices {
            let observations = try options.region.map {
                document.lines(overlapping: try PDFCLI.region($0, pageIndex: index))
            } ?? document.lines(onPage: index)
            for observation in observations where layer.includes(observation.origin) {
                let box = observation.regions.first(where: { $0.pageIndex == index })?.rectangle
                lines.append(LinesReport.Line(
                    page: index + 1,
                    id: observation.id,
                    origin: observation.origin.rawValue,
                    confidence: observation.confidence,
                    x: box?.x,
                    y: box?.y,
                    width: box?.width,
                    height: box?.height,
                    text: observation.text ?? ""
                ))
            }
        }

        if options.json {
            try PDFCLI.printJSON(LinesReport(fingerprint: document.source.fingerprint.description, lines: lines))
            return
        }
        for line in lines {
            let box = [line.x, line.y, line.width, line.height]
                .map { $0.map { String(format: "%.0f", $0) } ?? "?" }
                .joined(separator: ",")
            var prefix = "p\(line.page)".padding(toLength: 5, withPad: " ", startingAt: 0)
                + "[\(box)]".padding(toLength: 22, withPad: " ", startingAt: 0)
            if layer == .both {
                prefix += (line.origin == "native" ? "txt " : "ocr ")
            }
            if let confidence = line.confidence {
                prefix += String(format: "%3.0f%% ", confidence * 100)
            }
            print(prefix + line.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

struct LinesReport: Encodable {
    struct Line: Encodable {
        let page: Int
        let id: String
        let origin: String
        let confidence: Double?
        let x: Double?
        let y: Double?
        let width: Double?
        let height: Double?
        let text: String
    }

    let fingerprint: String
    let lines: [Line]
}

struct LinesOptions: Sendable, ArgumentGroup {
    @Arg("file", help: "The PDF.", default: "")
    var file: String

    @Opt("pages", short: "p", help: "Pages to list; all when absent.")
    var pages: String?

    @Opt("source", short: "s", default: "native", help: "native, ocr or both.")
    var source: String

    @Opt("region", short: "r", help: "Only lines intersecting x,y,width,height (PDF points, origin bottom left); needs one page.")
    var region: String?

    @Flag("json", help: "Print JSON.")
    var json: Bool

    init() {}
}
