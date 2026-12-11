import AppKit
import Foundation

@main
struct MFlowCLI {
    @MainActor static func main() async {
        do { try await run(Array(CommandLine.arguments.dropFirst())) }
        catch {
            FileHandle.standardError.write(Data(("mflow: " + error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    @MainActor private static func run(_ arguments: [String]) async throws {
        let help = "mflow inbox --count\nmflow send [files…] --to <channel or ID> [--thread last|ID] [-m text]"
        if arguments.isEmpty || arguments == ["--help"] { print(help); return }
        let directory = try TransferMailbox.directory()
        if arguments == ["inbox", "--count"] { print(directory.unread); return }
        guard arguments.first == "send" else { throw TransferFailure(help) }
        var channel: String?, thread: String?, message = "", files: [URL] = []
        var iterator = arguments.dropFirst().makeIterator()
        var positionalOnly = false
        while let arg = iterator.next() {
            if !positionalOnly && arg == "--" { positionalOnly = true; continue }
            if !positionalOnly, ["--to", "--thread", "-m"].contains(arg) {
                guard let value = iterator.next() else { throw TransferFailure("Missing value for " + arg) }
                switch arg {
                case "--to": channel = value
                case "--thread": thread = value
                default: message = value
                }
            } else {
                if !positionalOnly && arg.hasPrefix("-") { throw TransferFailure("Unknown option " + arg) }
                files.append(URL(filePath: arg))
            }
        }
        guard let channel else { throw TransferFailure("Specify a destination with --to.") }
        let matches = directory.destinations.filter { $0.matches(channel) }
        guard matches.count == 1, let destination = matches.first else {
            if matches.count > 1 {
                throw TransferFailure("Ambiguous channel. Use an ID: " + matches.map { $0.id }.joined(separator: ", "))
            }
            throw TransferFailure("Conversation not found in the signed-in workspace.")
        }
        if thread == "last" {
            guard let root = destination.latestThread else { throw TransferFailure("Open a thread in this channel first.") }
            thread = root
        }
        let id = try TransferMailbox.submit(files: files, directory: directory, channel: destination, thread: thread, message: message)
        guard NSWorkspace.shared.open(URL(string: "mflow://deliver/" + id.uuidString)!) else {
            throw TransferFailure("Open MFlow to deliver the pending request.")
        }
        let folder = try TransferMailbox.jobFolder(id)
        let result = folder.appending(path: "result.json")
        for _ in 0..<240 {
            if let bytes = try? Data(contentsOf: result), let receipt = try? JSONDecoder().decode(TransferReceipt.self, from: bytes) {
                try? FileManager.default.removeItem(at: folder)
                guard receipt.success else { throw TransferFailure(receipt.message) }
                print(receipt.message)
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw TransferFailure("Delivery has not been confirmed. Check MFlow before sending again.")
    }
}
