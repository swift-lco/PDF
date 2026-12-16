import Arguments
import Foundation
import PDFApple

// MARK: render

enum RenderCommand: BoundArgumentCommand {
    typealias Options = RenderOptions

    static let name = "render"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("Rasterize pages to PNG: write them with --output, or print base64 (one line per page) with --base64 or --data-uri."),
            try params(Options.self),
        ]
    }

    static func run(
        _ options: RenderOptions,
        invocation: ParsedInvocation
    ) async throws {
        let inline = options.base64 || options.dataURI
        guard options.output != nil || inline || options.json else {
            throw PDFCLIError.missing("Say where the pages go: --output DIR, --base64 or --data-uri.")
        }
        let input = try PDFInput(options.file)
        let renderer = try PDFPageRenderer(dpi: options.dpi, maxPixels: options.maxPixels)
        let count = try PDFPageRenderer.pageCount(input.data)
        let rendered = try renderer.render(input.data, pages: PDFCLI.pages(options.pages, count: count))

        var report: [RenderReport] = []
        for page in rendered {
            let path = try options.output.map {
                try PDFCLI.save(page.png, name: "\(input.stem)-page\(page.pageIndex + 1).png", in: $0)
            }
            let encoded = inline ? PDFCLI.base64(page.png, mediaType: "image/png", dataURI: options.dataURI) : nil
            report.append(RenderReport(
                page: page.pageIndex + 1,
                pixelWidth: page.pixelWidth,
                pixelHeight: page.pixelHeight,
                scale: page.scale,
                byteCount: page.png.count,
                path: path,
                base64: options.json ? encoded : nil
            ))
            if !options.json {
                if let encoded {
                    print(encoded)
                } else if let path {
                    print(path)
                }
            }
        }
        if options.json {
            try PDFCLI.printJSON(report)
        }
    }
}

struct RenderReport: Encodable {
    let page: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let scale: Double
    let byteCount: Int
    let path: String?
    let base64: String?
}

struct RenderOptions: Sendable, ArgumentGroup {
    @Arg("file", help: "The PDF.", default: "")
    var file: String

    @Opt("pages", short: "p", help: "Pages to render; all when absent.")
    var pages: String?

    @Opt("dpi", default: 144.0, help: "Resolution; 72 is one pixel per point.")
    var dpi: Double

    @Opt("max-pixels", default: 4096, help: "Bound on the longer side; the resolution drops to stay within it.")
    var maxPixels: Int

    @Opt("output", short: "o", help: "Directory to write <name>-page<N>.png into (made when missing; replaces earlier exports).")
    var output: String?

    @Flag("base64", help: "Print each PNG as base64, one line per page.")
    var base64: Bool

    @Flag("data-uri", help: "Like --base64, as data:image/png;base64,… URIs.")
    var dataURI: Bool

    @Flag("json", help: "Print JSON; base64 is included with --base64 or --data-uri.")
    var json: Bool

    init() {}
}

// MARK: images

enum ImagesCommand: BoundArgumentCommand {
    typealias Options = ImagesOptions

    static let name = "images"

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("List the embedded images; export them with --output, or print base64 with --base64 or --data-uri. JPEG and JPEG 2000 come out byte for byte, other or masked images as PNG with the mask as alpha. Inline images are not covered."),
            try params(Options.self),
        ]
    }

    static func run(
        _ options: ImagesOptions,
        invocation: ParsedInvocation
    ) async throws {
        let input = try PDFInput(options.file)
        let count = try PDFPageRenderer.pageCount(input.data)
        let extraction = try PDFImageExtractor().extract(input.data, pages: PDFCLI.pages(options.pages, count: count))

        var numbered = Array(extraction.images.enumerated().map { ($0.offset + 1, $0.element) })
        if let number = options.number {
            guard number >= 1, number <= numbered.count else {
                throw PDFCLIError.noSuchImage(number, count: numbered.count)
            }
            numbered = [numbered[number - 1]]
        }

        let inline = options.base64 || options.dataURI
        var report: [ImagesReport.Image] = []
        for (number, image) in numbered {
            let path = try options.output.map {
                try PDFCLI.save(image.data, name: "\(input.stem)-image\(number).\(image.format.fileExtension)", in: $0)
            }
            let encoded = inline
                ? PDFCLI.base64(image.data, mediaType: Self.mediaType(image.format), dataURI: options.dataURI)
                : nil
            report.append(ImagesReport.Image(
                number: number,
                name: image.name,
                pages: image.pageIndices.map { $0 + 1 },
                width: image.width,
                height: image.height,
                bitsPerComponent: image.bitsPerComponent,
                colorSpace: image.colorSpace,
                hasMask: image.hasMask,
                maskApplied: image.maskApplied,
                format: image.format.rawValue,
                byteCount: image.data.count,
                fingerprint: image.fingerprint.description,
                path: path,
                base64: options.json ? encoded : nil
            ))
            if !options.json, let encoded {
                print(encoded)
            }
        }
        let skipped = extraction.skipped.map {
            ImagesReport.Skipped(name: $0.name, page: $0.pageIndex + 1, reason: $0.reason)
        }

        if options.json {
            try PDFCLI.printJSON(ImagesReport(
                fingerprint: extraction.sourceFingerprint.description,
                images: report,
                skipped: skipped
            ))
            return
        }
        if inline {
            return
        }
        for image in report {
            let pages = image.pages.count == 1 ? "page \(image.pages[0])" : "pages \(PDFCLI.pageList(image.pages.map { $0 - 1 }))"
            var line = "#\(image.number)".padding(toLength: 5, withPad: " ", startingAt: 0)
                + image.format.padding(toLength: 9, withPad: " ", startingAt: 0)
                + "\(image.width)x\(image.height)".padding(toLength: 12, withPad: " ", startingAt: 0)
                + "\(image.colorSpace) \(image.bitsPerComponent)-bit".padding(toLength: 22, withPad: " ", startingAt: 0)
                + PDFCLI.size(image.byteCount).padding(toLength: 10, withPad: " ", startingAt: 0)
                + pages
            if image.hasMask {
                line += image.maskApplied ? "  alpha" : "  (mask not applied)"
            }
            if let path = image.path {
                line += "  → \(path)"
            }
            print(line)
        }
        if report.isEmpty {
            PDFCLI.note("No embedded images\(skipped.isEmpty ? "." : " could be exported.")")
        }
        for item in skipped {
            PDFCLI.note("skipped \(item.name) on page \(item.page): \(item.reason)")
        }
    }

    private static func mediaType(
        _ format: PDFImageFormat
    ) -> String {
        switch format {
        case .jpeg: "image/jpeg"
        case .jpeg2000: "image/jp2"
        case .png: "image/png"
        }
    }
}

struct ImagesReport: Encodable {
    struct Image: Encodable {
        let number: Int
        let name: String
        let pages: [Int]
        let width: Int
        let height: Int
        let bitsPerComponent: Int
        let colorSpace: String
        let hasMask: Bool
        let maskApplied: Bool
        let format: String
        let byteCount: Int
        let fingerprint: String
        let path: String?
        let base64: String?
    }

    struct Skipped: Encodable {
        let name: String
        let page: Int
        let reason: String
    }

    let fingerprint: String
    let images: [Image]
    let skipped: [Skipped]
}

struct ImagesOptions: Sendable, ArgumentGroup {
    @Arg("file", help: "The PDF.", default: "")
    var file: String

    @Opt("pages", short: "p", help: "Pages to scan; all when absent.")
    var pages: String?

    @Opt("number", short: "n", help: "Only image #N of the listing.")
    var number: Int?

    @Opt("output", short: "o", help: "Directory to write <name>-image<N>.<ext> into (made when missing; replaces earlier exports).")
    var output: String?

    @Flag("base64", help: "Print each image as base64, one line per image, instead of the listing.")
    var base64: Bool

    @Flag("data-uri", help: "Like --base64, as data:<type>;base64,… URIs.")
    var dataURI: Bool

    @Flag("json", help: "Print JSON; base64 is included with --base64 or --data-uri.")
    var json: Bool

    init() {}
}
