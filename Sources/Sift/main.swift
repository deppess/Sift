import Foundation
import SiftCLI

@main
struct SiftCommand {
    static func main() {
        SiftCLI.relaunchWithLeanAllocatorIfNeeded()
        let status = SiftCLI.run(arguments: Array(CommandLine.arguments.dropFirst()))
        SiftCLI.tracePeakMemory()
        Foundation.exit(status)
    }
}
