import Foundation
import XiaoyuzhouExporterCore

@main
enum Main {
    static func main() async {
        let cli = ExporterCLI()
        let code = await cli.run(arguments: CommandLine.arguments)
        exit(code)
    }
}
