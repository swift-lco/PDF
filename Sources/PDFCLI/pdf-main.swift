import Arguments
import Foundation

@main
enum PDFCommand: ArgumentCommand {
    static let name = "pdf"
    static let defaultChild = HelpCommand.self

    static let children: [ArgumentCommandType] = [
        HelpCommand.self,
        InfoCommand.self,
        TextCommand.self,
        SearchCommand.self,
        LinesCommand.self,
        RenderCommand.self,
        ImagesCommand.self,
    ]

    static func components() throws -> [CommandComponentLowerable] {
        [
            about("Read text, search, inspect lines, render pages and export embedded images of a PDF. Pages are numbered from 1; --pages takes 3, 1-4, 2- or 1,3,5-7. Coordinates are PDF points with the origin at the bottom left. OCR (--source ocr or both) runs Vision over every page."),
        ]
    }

    static func main() async {
        await ArgumentProgram.main(
            command: Self.self,
            errorHandler: { error in
                PDFCLI.writeError(error)
                return 1
            }
        )
    }
}

enum HelpCommand: RunnableArgumentCommand {
    static let name = "help"

    static func run(
        _ invocation: ParsedInvocation
    ) async throws {
        print(
            ArgumentHelpRenderer().render(
                command: try PDFCommand.spec()
            )
        )
    }
}
