import Foundation
import Darwin
import Dispatch
import ShelfMediaCore

// A single request, a single reply, then exit. No GUI, shelf store, settings,
// credentials, network calls or persistent service in this process.
let parent = getppid()
let monitor = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global(qos: .utility))
monitor.setEventHandler { Darwin._exit(75) }
monitor.resume()
if parent <= 1 || getppid() != parent { Darwin._exit(75) }
guard let request = MediaWorkerRequest(arguments: Array(CommandLine.arguments.dropFirst())) else { Darwin.exit(64) }
if case .image(_, let destination, _) = request {
    let directory = destination.deletingLastPathComponent()
    let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard directory.lastPathComponent.hasPrefix(".DropShelf-Image-"),
          destination.deletingPathExtension().lastPathComponent == "result",
          values?.isDirectory == true, values?.isSymbolicLink != true else { Darwin.exit(64) }
}
let reply = MediaOperations.perform(request)
do {
    let encoded = try JSONEncoder().encode(reply)
    guard encoded.count <= MediaWorkerReply.maximumReplyBytes else { Darwin.exit(65) }
    try FileHandle.standardOutput.write(contentsOf: encoded)
} catch { Darwin.exit(74) }
monitor.cancel()
