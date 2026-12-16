import Foundation
import PDFApple
import PDFCore
import Readers
import Writers

enum PDFCLI {}

enum PDFCLIError: Error, LocalizedError {
    case missing(String)
    case invalidPages(String)
    case pageOutOfRange(Int, count: Int)
    case invalidSource(String, allowed: [String])
    case invalidRegion(String)
    case noSuchImage(Int, count: Int)
    case noText(page: Int, source: String)

    var errorDescription: String? {
        switch self {
        case .missing(let message):
            return message
        case .invalidPages(let text):
            return "'\(text)' is not a page selection; use 3, 1-4, 2- or 1,3,5-7."
        case .pageOutOfRange(let page, let count):
            return "Page \(page) does not exist; the document has \(count) page\(count == 1 ? "" : "s")."
        case .invalidSource(let text, let allowed):
            return "'\(text)' is not a source; use \(allowed.joined(separator: ", "))."
        case .invalidRegion(let text):
            return "'\(text)' is not a region; use x,y,width,height in PDF points."
        case .noSuchImage(let number, let count):
            return "No image #\(number); the selection has \(count)."
        case .noText(let page, let source):
            return "Page \(page) has no \(source) text."
        }
    }
}

/// Which text layer a command reads.
enum PDFTextLayer: String, CaseIterable {
    case native
    case ocr
    case both

    static func parse(
        _ text: String,
        allowBoth: Bool
    ) throws -> PDFTextLayer {
        let allowed = allowBoth ? allCases : [.native, .ocr]
        guard let layer = PDFTextLayer(rawValue: text.lowercased()), allowed.contains(layer) else {
            throw PDFCLIError.invalidSource(text, allowed: allowed.map(\.rawValue))
        }
        return layer
    }

    var needsRecognition: Bool {
        self != .native
    }

    /// The text snapshot ID PDFApple gives this layer.
    var snapshotID: String {
        self == .ocr ? "vision" : "native"
    }

    func includes(
        _ origin: PDFElementOrigin
    ) -> Bool {
        switch self {
        case .native: origin == .native
        case .ocr: origin == .recognition
        case .both: origin == .native || origin == .recognition
        }
    }
}

/// One PDF read once from disk; every command works from these bytes.
struct PDFInput {
    let url: URL
    let data: Data

    init(
        _ path: String?
    ) throws {
        guard let path, !path.isEmpty else {
            throw PDFCLIError.missing("Give a PDF file.")
        }
        let url = URL(fileURLWithPath: PDFCLI.expandingTilde(path)).standardizedFileURL
        self.url = url
        self.data = try DataFileReader(url).read().data
    }

    var stem: String {
        url.deletingPathExtension().lastPathComponent
    }

    func snapshot(
        recognition: Bool
    ) throws -> PDFDocumentSnapshot {
        try PDFDocumentReader().read(data, origin: url, recognition: recognition ? .vision : .none)
    }
}

extension PDFCLI {
    static func writeError(
        _ error: any Error
    ) {
        let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        fputs("pdf: \(message)\n", stderr)
    }

    static func note(
        _ message: String
    ) {
        fputs("\(message)\n", stderr)
    }

    static func expandingTilde(
        _ path: String
    ) -> String {
        (path as NSString).expandingTildeInPath
    }

    /// Zero-based indices for a 1-based selection such as `1-3,5,7-`; every page when absent.
    static func pages(
        _ selection: String?,
        count: Int
    ) throws -> [Int] {
        guard let selection, !selection.isEmpty else {
            return Array(0..<count)
        }
        var result: [Int] = []
        for part in selection.split(separator: ",") {
            let piece = part.trimmingCharacters(in: .whitespaces)
            let bounds = piece.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            let first: Int
            let last: Int
            switch bounds.count {
            case 1:
                guard let page = Int(bounds[0]) else { throw PDFCLIError.invalidPages(selection) }
                first = page
                last = page
            case 2:
                guard let start = bounds[0].isEmpty ? 1 : Int(bounds[0]),
                      let end = bounds[1].isEmpty ? count : Int(bounds[1]),
                      start <= end else {
                    throw PDFCLIError.invalidPages(selection)
                }
                first = start
                last = end
            default:
                throw PDFCLIError.invalidPages(selection)
            }
            for page in [first, last] where page < 1 || page > count {
                throw PDFCLIError.pageOutOfRange(page, count: count)
            }
            for page in first...last where !result.contains(page - 1) {
                result.append(page - 1)
            }
        }
        return result
    }

    static func region(
        _ text: String,
        pageIndex: Int
    ) throws -> PDFPageRegion {
        let numbers = text.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard numbers.count == 4,
              let rectangle = try? PDFRectangle(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]) else {
            throw PDFCLIError.invalidRegion(text)
        }
        return try PDFPageRegion(pageIndex: pageIndex, rectangle: rectangle)
    }

    static func printJSON<Value: Encodable>(
        _ value: Value
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
    }

    static func base64(
        _ data: Data,
        mediaType: String,
        dataURI: Bool
    ) -> String {
        let encoded = data.base64EncodedString()
        return dataURI ? "data:\(mediaType);base64,\(encoded)" : encoded
    }

    /// Writes `data` as `name` inside `directory`, replacing a previous export.
    static func save(
        _ data: Data,
        name: String,
        in directory: String
    ) throws -> String {
        let url = URL(fileURLWithPath: expandingTilde(directory), isDirectory: true)
            .appendingPathComponent(name)
        try FileWriter(url).write(data, options: .overwriteWithoutBackup)
        return url.path
    }

    static func points(
        _ value: Double
    ) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }

    static func size(
        _ bytes: Int
    ) -> String {
        bytes < 1024 ? "\(bytes) B"
            : bytes < 1024 * 1024 ? String(format: "%.1f KB", Double(bytes) / 1024)
            : String(format: "%.1f MB", Double(bytes) / 1024 / 1024)
    }

    /// Page numbers as `1-3, 5`.
    static func pageList(
        _ indices: [Int]
    ) -> String {
        var runs: [String] = []
        var start: Int?
        var previous: Int?
        for page in indices.map({ $0 + 1 }) + [Int.min] {
            if let last = previous, page == last + 1 {
                previous = page
                continue
            }
            if let first = start, let last = previous {
                runs.append(first == last ? "\(first)" : "\(first)-\(last)")
            }
            start = page
            previous = page
        }
        return runs.joined(separator: ", ")
    }
}
