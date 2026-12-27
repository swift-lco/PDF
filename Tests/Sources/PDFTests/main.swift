import Foundation
import CoreGraphics
import CoreText
import ImageIO
import IO
import Position
import Primitives
import PDFCore
import PDFApple
import PDF
import Schema

private enum TestFailure: Error {
    case unexpected_result(String)
    case fixture_unavailable
}

@main
struct PDFTests {
    static func main() throws {
        try testModelInvariants()
        try testLineObservationAndSchema()
        try testNativePDFNavigation()
        try testOpening()
        try testRenderingAndImages()
        try testIntegratedVision()
        print("t_pdf: passed")
    }

    private static func testModelInvariants() throws {
        let text = try PDFPageTextSnapshot(id: "native", source: .native, text: "123.45")
        let bounds = try PDFRectangle(x: 0, y: 0, width: 200, height: 100)
        let page = try PDFPageRecord(index: 0, bounds: bounds, textSnapshots: [text])
        let reference = try PDFTextReference(
            pageIndex: 0,
            snapshotID: "native",
            snapshotFingerprint: text.fingerprint,
            start: Position.Offset<Position.Unit.UTF16>(0),
            end: Position.Offset<Position.Unit.UTF16>(text.utf16Count)
        )
        let node = PDFStructureGraph.Node(
            id: "page:0/text:0",
            value: try PDFElement(kind: .text, text: text.text, origin: .native, anchors: [.text(reference)])
        )
        let graph = try PDFStructureGraph(nodes: [node], edges: [])
        let source = try PDFSource(fingerprint: .fingerprint(for: Data()), byteCount: 0)
        let result = try PDFDocumentSnapshot(source: source, pages: [page], graph: graph)
        guard result.graph.nodes.count == 1,
              result.page(at: 0)?.index == 0,
              result.page(at: 1) == nil,
              result.node(id: node.id)?.id == node.id,
              try result.resolve(reference) == text.text else {
            throw TestFailure.unexpected_result("model navigation")
        }

        let stale = try PDFTextReference(
            pageIndex: 0,
            snapshotID: "native",
            snapshotFingerprint: .fingerprint(for: "stale"),
            start: Position.Offset<Position.Unit.UTF16>(0),
            end: Position.Offset<Position.Unit.UTF16>(1)
        )
        let staleGraph = try PDFStructureGraph(
            nodes: [.init(id: "stale", value: try PDFElement(
                kind: .text, origin: .native, anchors: [.text(stale)]
            ))],
            edges: []
        )
        do {
            _ = try PDFDocumentSnapshot(source: source, pages: [page], graph: staleGraph)
            throw TestFailure.unexpected_result("stale reference accepted")
        } catch PDFModelError.stale_text_snapshot(let id) where id == "native" {}

        do {
            _ = try result.resolve(stale)
            throw TestFailure.unexpected_result("stale reference resolved")
        } catch PDFModelError.stale_text_snapshot(let id) where id == "native" {}

        do {
            _ = try PDFNativeReader().read(Data())
            throw TestFailure.unexpected_result("invalid PDF accepted")
        } catch PDFReadError.invalid_document {}
    }

    private static func testLineObservationAndSchema() throws {
        let document = try PDFReader.read(makePDFDocument())
        let original = document.nodes(onPage: 0, kind: .line)
        let lines = document.lines(onPage: 0)
        guard !lines.isEmpty, lines.count == original.count else {
            throw TestFailure.unexpected_result("line observation count")
        }
        for (line, node) in zip(lines, original) {
            guard line.id == node.id,
                  line.text == node.value.text,
                  line.origin == node.value.origin,
                  let reference = line.textReferences.first,
                  try document.resolve(reference) == line.text,
                  line.regions.first?.pageIndex == 0 else {
                throw TestFailure.unexpected_result("line observation provenance")
            }
        }

        let pageRegion = try PDFPageRegion(
            pageIndex: 0,
            rectangle: PDFRectangle(x: 0, y: 0, width: 612, height: 792)
        )
        guard document.lines(overlapping: pageRegion) == lines,
              document.lines(onPage: 2).isEmpty else {
            throw TestFailure.unexpected_result("line observation queries")
        }

        let data = try JSONEncoder().encode(lines[0])
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        try PDFLineObservation.jsonschema.validate(json)
        let referenceData = try JSONEncoder().encode(lines[0].textReferences[0])
        let referenceJSON = try JSONDecoder().decode(JSONValue.self, from: referenceData)
        try PDFTextReference.jsonschema.validate(referenceJSON)
        let regionData = try JSONEncoder().encode(pageRegion)
        let regionJSON = try JSONDecoder().decode(JSONValue.self, from: regionData)
        try PDFPageRegion.jsonschema.validate(regionJSON)
    }

    private static func testNativePDFNavigation() throws {
        let data = try makePDFDocument()
        let document = try PDFNativeReader().read(data)
        let facade = try PDFReader.read(data)
        guard facade.source.fingerprint == document.source.fingerprint,
              document.pages.count == 2,
              document.source.byteCount == data.count,
              document.source.fingerprint == .fingerprint(for: data),
              document.page(at: 0)?.textSnapshots.first?.text.contains("Invoice 0007") == true,
              document.page(at: 1)?.textSnapshots.first?.text.contains("Second page") == true else {
            throw TestFailure.unexpected_result("native two-page PDF ingestion")
        }

        let lines = document.nodes(onPage: 0, kind: .line)
        guard lines.count >= 2,
              lines.contains(where: { $0.value.text?.contains("Invoice 0007") == true }),
              lines.contains(where: { $0.value.text?.contains("Total 123.45") == true }) else {
            throw TestFailure.unexpected_result("physical native lines")
        }

        let children = document.children(of: "page:0")
        guard children.filter({ $0.value.kind == .line }).count == lines.count,
              children.contains(where: { $0.value.kind == .text }) else {
            throw TestFailure.unexpected_result("page containment")
        }

        for line in lines {
            var textReference: PDFTextReference?
            var pageRegion: PDFPageRegion?
            for anchor in line.value.anchors {
                switch anchor {
                case .text(let reference):
                    textReference = reference
                case .region(let region):
                    pageRegion = region
                }
            }
            guard let textReference, let pageRegion,
                  try document.resolve(textReference) == line.value.text,
                  pageRegion.pageIndex == 0,
                  document.nodes(overlapping: pageRegion, kind: .line).contains(where: { $0.id == line.id }) else {
                throw TestFailure.unexpected_result("line text and geometry")
            }
        }

        let follows = document.graph.edges.filter { $0.value == .follows && $0.source.hasPrefix("page:0/") }
        guard follows.count == lines.count - 1 else {
            throw TestFailure.unexpected_result("native reading order")
        }
        let outside = try PDFPageRegion(
            pageIndex: 0,
            rectangle: PDFRectangle(x: 1000, y: 1000, width: 20, height: 20)
        )
        guard document.nodes(overlapping: outside, kind: .line).isEmpty,
              document.nodes(onPage: 2).isEmpty else {
            throw TestFailure.unexpected_result("region and page filtering")
        }
    }

    private static func testOpening() throws {
        let data = try makePDFDocument()
        let whole = try PDFReader.read(data)
        let opening = try PDFOpening(data, pages: 1)
        guard opening.pageCount == whole.pages.count,
              opening.pages.count == 1,
              opening.pages[0] == whole.pages[0].textSnapshots.first?.text ?? "" else {
            throw TestFailure.unexpected_result("opening pages")
        }
        do {
            _ = try PDFOpening(Data("no pdf".utf8))
            throw TestFailure.unexpected_result("opening of something else")
        } catch PDFReadError.invalid_document {}
    }

    private static func testIntegratedVision() throws {
        let data = try makePDFDocument()
        let native = try PDFReader.read(data)
        let integrated = try PDFReader.read(data, recognition: .vision)
        guard integrated.source == native.source,
              integrated.pages.count == native.pages.count,
              integrated.graph.nodes.count >= native.graph.nodes.count else {
            throw TestFailure.unexpected_result("integrated source and pages")
        }

        for page in native.pages {
            let updatedPage = integrated.pages[page.index]
            guard updatedPage.textSnapshots.first == page.textSnapshots.first,
                  let recognized = updatedPage.textSnapshots.first(where: { $0.id == "vision" }),
                  recognized.source == .recognized,
                  integrated.node(id: "page:\(page.index)/vision")?.value.origin == .recognition else {
                throw TestFailure.unexpected_result("native preservation and recognized snapshot")
            }
            let originalLineIDs = native.nodes(onPage: page.index, kind: .line).map(\.id)
            let preservedLineIDs = integrated.nodes(onPage: page.index, kind: .line)
                .filter { $0.value.origin == .native }.map(\.id)
            guard preservedLineIDs == originalLineIDs else {
                throw TestFailure.unexpected_result("native line preservation")
            }
            let observations = integrated.lines(onPage: page.index)
            guard observations.count == integrated.nodes(onPage: page.index, kind: .line).count,
                  observations.filter({ $0.origin == .native }).count == originalLineIDs.count else {
                throw TestFailure.unexpected_result("integrated line observations")
            }
            let visionLines = integrated.nodes(onPage: page.index, kind: .line)
                .filter { $0.value.origin == .recognition }
            let assembledText = visionLines.compactMap { $0.value.text }.joined(separator: "\n")
            guard recognized.text == assembledText else {
                throw TestFailure.unexpected_result("OCR text assembly")
            }
            for line in visionLines {
                let references = line.value.anchors.compactMap { anchor -> PDFTextReference? in
                    guard case .text(let reference) = anchor else { return nil }
                    return reference
                }
                guard references.count == 1,
                      let reference = references.first,
                      reference.snapshotID == "vision",
                      try integrated.resolve(reference) == line.value.text,
                      let confidence = line.value.confidence,
                      (0...1).contains(confidence) else {
                    throw TestFailure.unexpected_result("OCR source reference or confidence")
                }
            }
        }

        let blank = try makeBlankPDF()
        let blankDocument = try PDFReader.read(blank, recognition: .vision)
        guard blankDocument.pages.count == 1,
              let emptyOCR = blankDocument.pages[0].textSnapshots.first(where: { $0.id == "vision" }),
              emptyOCR.source == .recognized,
              emptyOCR.text.isEmpty,
              blankDocument.nodes(onPage: 0, kind: .line).isEmpty else {
            throw TestFailure.unexpected_result("zero-observation OCR page")
        }

        let imageOnly = try makeImageOnlyPDF()
        let imageNative = try PDFReader.read(imageOnly)
        guard imageNative.pages.count == 1,
              imageNative.pages[0].textSnapshots.isEmpty else {
            throw TestFailure.unexpected_result("image-only PDF has native text")
        }
        let evidence = try PDFVisionReader().extract(imageOnly)
        let imageIntegrated = try imageNative.incorporating(evidence)
        let imageLines = imageIntegrated.nodes(onPage: 0, kind: .line)
            .filter { $0.value.origin == .recognition }
        guard imageLines.contains(where: { $0.value.text?.uppercased().contains("INVOICE") == true }),
              imageIntegrated.pages[0].textSnapshots.contains(where: { $0.source == .recognized }) else {
            throw TestFailure.unexpected_result("image-only OCR recognition")
        }
        for line in imageLines {
            guard let region = line.value.anchors.compactMap({ anchor -> PDFPageRegion? in
                guard case .region(let region) = anchor else { return nil }
                return region
            }).first,
            imageIntegrated.nodes(overlapping: region, kind: .line).contains(where: { $0.id == line.id }) else {
                throw TestFailure.unexpected_result("OCR line geometry")
            }
        }

        do {
            _ = try imageIntegrated.incorporating(evidence)
            throw TestFailure.unexpected_result("duplicate recognition accepted")
        } catch PDFVisionIntegrationError.already_recognized(let page) where page == 0 {}

        do {
            _ = try native.incorporating(evidence)
            throw TestFailure.unexpected_result("cross-document OCR accepted")
        } catch PDFVisionIntegrationError.source_mismatch {}
    }

    /// Width in pixels of everything darker than mid-grey.
    private static func inkWidth(_ image: CGImage) -> Int? {
        var pixels = [UInt8](repeating: 255, count: image.width * image.height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard drawn else { return nil }
        let columns = pixels.indices.lazy.filter { pixels[$0] < 128 }.map { $0 % image.width }
        guard let first = columns.min(), let last = columns.max() else { return nil }
        return last - first + 1
    }

    private static func testRenderingAndImages() throws {
        let imageOnly = try makeImageOnlyPDF()

        let actual = try PDFPageRenderer(dpi: 72).render(imageOnly)
        guard actual.count == 1,
              actual[0].pixelWidth == 600, actual[0].pixelHeight == 800,
              let decoded = decodePNG(actual[0].png),
              decoded.width == 600, decoded.height == 800 else {
            throw TestFailure.unexpected_result("72 dpi render size")
        }
        let doubled = try PDFPageRenderer(dpi: 144).render(imageOnly)
        guard let enlarged = decodePNG(doubled[0].png),
              let ink = inkWidth(decoded), let enlargedInk = inkWidth(enlarged),
              abs(Double(enlargedInk) / Double(ink) - 2) < 0.1 else {
            throw TestFailure.unexpected_result("page content does not grow with the dpi")
        }
        let bounded = try PDFPageRenderer(dpi: 144, maxPixels: 1000).render(imageOnly, pages: [0])
        guard bounded.count == 1,
              bounded[0].pixelWidth == 750, bounded[0].pixelHeight == 1000,
              abs(bounded[0].scale - 1.25) < 0.0001 else {
            throw TestFailure.unexpected_result("render pixel bound")
        }
        do {
            _ = try PDFPageRenderer().render(imageOnly, pages: [1])
            throw TestFailure.unexpected_result("render of a missing page")
        } catch PDFRenderError.missing_page(1) {}

        let blank = try PDFImageExtractor().extract(try makeBlankPDF())
        guard blank.images.isEmpty, blank.skipped.isEmpty else {
            throw TestFailure.unexpected_result("blank PDF images")
        }

        // The same image on two pages is reported once, with both pages.
        let shared = try PDFImageExtractor().extract(try makeTwoPageImagePDF())
        guard shared.skipped.isEmpty, shared.images.count == 1,
              let image = shared.images.first,
              image.pageIndices == [0, 1],
              image.width == 1200, image.height == 1600,
              image.fingerprint == .fingerprint(for: image.data),
              let pixels = decodePNGOrJPEG(image.data),
              pixels.width == 1200, pixels.height == 1600 else {
            throw TestFailure.unexpected_result("shared image extraction")
        }
        if image.hasMask, !image.maskApplied {
            throw TestFailure.unexpected_result("shared image mask not applied")
        }

        // A soft mask becomes the PNG's alpha channel.
        let masked = try PDFImageExtractor().extract(try makeMaskedImagePDF())
        guard masked.images.count == 1,
              let maskedImage = masked.images.first,
              maskedImage.hasMask, maskedImage.maskApplied,
              maskedImage.format == .png,
              let alpha = alphaSamples(maskedImage.data),
              alpha.width == 100, alpha.height == 100,
              alpha.at(10, 50) > 250, alpha.at(90, 50) < 5 else {
            throw TestFailure.unexpected_result("soft mask as alpha")
        }
    }

    private static func decodePNG(
        _ data: Data
    ) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png" else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func decodePNGOrJPEG(
        _ data: Data
    ) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private struct AlphaPlane {
        let width: Int
        let height: Int
        let samples: [UInt8]

        /// Alpha at pixel (x, y), y counted from the top.
        func at(_ x: Int, _ y: Int) -> UInt8 {
            samples[(y * width + x) * 4 + 3]
        }
    }

    private static func alphaSamples(
        _ data: Data
    ) -> AlphaPlane? {
        guard let image = decodePNG(data) else { return nil }
        let width = image.width
        let height = image.height
        var samples = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = samples.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? AlphaPlane(width: width, height: height, samples: samples) : nil
    }

    private static func pdf(
        pages: Int,
        draw: (CGContext, CGRect) -> Void
    ) throws -> Data {
        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output as CFMutableData) else {
            throw TestFailure.fixture_unavailable
        }
        var bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
        guard let pdf = CGContext(consumer: consumer, mediaBox: &bounds, nil) else {
            throw TestFailure.fixture_unavailable
        }
        for _ in 0..<pages {
            pdf.beginPDFPage(nil)
            draw(pdf, bounds)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        return output as Data
    }

    private static func makeTwoPageImagePDF() throws -> Data {
        guard let bitmap = CGContext(
            data: nil,
            width: 1200,
            height: 1600,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw TestFailure.fixture_unavailable
        }
        bitmap.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 1200, height: 1600))
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(CGRect(x: 100, y: 100, width: 400, height: 300))
        guard let image = bitmap.makeImage() else { throw TestFailure.fixture_unavailable }
        return try pdf(pages: 2) { context, bounds in
            context.draw(image, in: bounds)
        }
    }

    /// Left half opaque red, right half fully transparent.
    private static func makeMaskedImagePDF() throws -> Data {
        guard let bitmap = CGContext(
            data: nil,
            width: 100,
            height: 100,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw TestFailure.fixture_unavailable
        }
        bitmap.clear(CGRect(x: 0, y: 0, width: 100, height: 100))
        bitmap.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 50, height: 100))
        guard let image = bitmap.makeImage() else { throw TestFailure.fixture_unavailable }
        return try pdf(pages: 1) { context, _ in
            context.draw(image, in: CGRect(x: 100, y: 100, width: 200, height: 200))
        }
    }

    private static func makeBlankPDF() throws -> Data {
        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output as CFMutableData) else {
            throw TestFailure.fixture_unavailable
        }
        var bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
        guard let pdf = CGContext(consumer: consumer, mediaBox: &bounds, nil) else {
            throw TestFailure.fixture_unavailable
        }
        pdf.beginPDFPage(nil)
        pdf.endPDFPage()
        pdf.closePDF()
        return output as Data
    }

    /// Image-only PDF generated in memory: no private PDF or embedded text layer.
    private static func makeImageOnlyPDF() throws -> Data {
        guard let bitmap = CGContext(
            data: nil,
            width: 1200,
            height: 1600,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw TestFailure.fixture_unavailable
        }
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 1200, height: 1600))
        bitmap.setFillColor(CGColor(gray: 0, alpha: 1))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 76, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font
        ]
        for (line, y) in [("INVOICE 4242", CGFloat(1250)), ("TOTAL 75.00", CGFloat(1090))] {
            bitmap.textMatrix = .identity
            bitmap.textPosition = CGPoint(x: 100, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(
                NSAttributedString(string: line, attributes: attributes)
            ), bitmap)
        }
        guard let image = bitmap.makeImage() else { throw TestFailure.fixture_unavailable }

        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output as CFMutableData) else {
            throw TestFailure.fixture_unavailable
        }
        var bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
        guard let pdf = CGContext(consumer: consumer, mediaBox: &bounds, nil) else {
            throw TestFailure.fixture_unavailable
        }
        pdf.beginPDFPage(nil)
        pdf.draw(image, in: bounds)
        pdf.endPDFPage()
        pdf.closePDF()
        return output as Data
    }

    /// Deterministic, real two-page PDF; no external fixture path or OCR dependency.
    private static func makePDFDocument() throws -> Data {
        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output as CFMutableData) else {
            throw TestFailure.fixture_unavailable
        }
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw TestFailure.fixture_unavailable
        }
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font
        ]

        func draw(_ string: String, atY y: CGFloat) {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: 72, y: y)
            CTLineDraw(line, context)
        }

        context.beginPDFPage(nil)
        draw("Invoice 0007", atY: 710)
        draw("Total 123.45", atY: 670)
        context.endPDFPage()
        context.beginPDFPage(nil)
        draw("Second page", atY: 710)
        context.endPDFPage()
        context.closePDF()
        return output as Data
    }
}
