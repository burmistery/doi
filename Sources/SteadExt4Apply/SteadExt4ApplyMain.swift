import Foundation
import SteadExt4ApplyKit

@main
enum SteadExt4ApplyMain {
    static func main() {
        let code = Ext4ApplyCLI.run(arguments: Array(CommandLine.arguments.dropFirst()))
        exit(code)
    }
}
