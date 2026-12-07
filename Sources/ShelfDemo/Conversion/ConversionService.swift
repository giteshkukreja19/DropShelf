import Foundation
import Combine

/// Queues conversion tasks and runs them sequentially. UI observes
/// `progress` (per source-item id) and `failures` (a passthrough subject).
///
/// Note: this is a `@MainActor ObservableObject` rather than an actor so
/// SwiftUI views can `@ObservedObject` it. Heavy work runs on a background
/// queue inside the per-task implementation.
@MainActor
final class ConversionService: ObservableObject {
    /// 0...1 progress per source ShelfItem.id while a task is in flight.
    /// Absent → idle. 1.0 is set briefly on completion before the entry is
    /// removed.
    @Published private(set) var progress: [UUID: Double] = [:]

    /// Fires when a converted file is ready, with the shelf to receive it.
    let completed = PassthroughSubject<(URL, UUID /* shelfID */), Never>()

    /// Fires when an active task fails; explicitly cancelled tasks are suppressed.
    let failed = PassthroughSubject<ConversionError, Never>()

    private struct QueuedTask {
        let token = UUID()
        let itemID: UUID
        let shelfID: UUID
        let source: URL
        let target: ConversionTarget
    }

    private var queue: [QueuedTask] = []
    private var inFlight: QueuedTask?
    private var inFlightCancelled = false
    private var inFlightVideoHandle: VideoConverter.Handle?
    private var inFlightImageControl: ShelfMediaWorkerClient.Control?
    private let workQueue = DispatchQueue(
        label: "shelfdemo.conversion.work", qos: .userInitiated
    )

    func enqueue(
        sourceItemID: UUID,
        shelfID: UUID,
        source: URL,
        target: ConversionTarget
    ) {
        guard inFlight?.itemID != sourceItemID, !queue.contains(where: { $0.itemID == sourceItemID }) else { return }
        queue.append(QueuedTask(
            itemID: sourceItemID, shelfID: shelfID,
            source: source, target: target
        ))
        progress[sourceItemID] = 0
        runNextIfIdle()
    }

    /// Cancels the in-flight task for `itemID` (if any) and removes any
    /// queued tasks for the same item. No-op otherwise.
    func cancel(itemID: UUID) {
        queue.removeAll { $0.itemID == itemID }
        if inFlight?.itemID == itemID {
            inFlightCancelled = true
            inFlightVideoHandle?.cancel()
            inFlightImageControl?.cancel()
        }
        progress.removeValue(forKey: itemID)
    }

    /// Cancels everything. Used at app quit.
    func cancelAll() {
        queue.removeAll()
        inFlightCancelled = inFlight != nil
        inFlightVideoHandle?.cancel()
        inFlightImageControl?.cancel()
        progress.removeAll()
    }

    // MARK: - Internals

    private func runNextIfIdle() {
        guard inFlight == nil, !queue.isEmpty else { return }
        let task = queue.removeFirst()
        inFlight = task
        inFlightCancelled = false

        if task.target == .mp4 {
            let handle = VideoConverter.convertToMP4(
                source: task.source,
                progress: { [weak self] p in
                    guard let self, self.inFlight?.token == task.token, !self.inFlightCancelled else { return }
                    self.progress[task.itemID] = p
                },
                completion: { [weak self] result in
                    self?.finish(task: task, result: result)
                }
            )
            // A synchronous failure can start the next job before convert returns.
            // Never overwrite that new job's cancellation handle.
            if inFlight?.token == task.token { inFlightVideoHandle = handle }
        } else {
            let control = ShelfMediaWorkerClient.Control()
            inFlightImageControl = control
            workQueue.async { [weak self] in
                let result: Result<URL, ConversionError>
                do {
                    let url = try autoreleasepool { try ImageConverter.convert(source: task.source, target: task.target, control: control) }
                    result = .success(url)
                } catch is CancellationError {
                    result = .failure(.cancelled)
                } catch let e as ConversionError {
                    result = .failure(e)
                } catch {
                    result = .failure(.encodingFailed(
                        reason: error.localizedDescription
                    ))
                }
                Task { @MainActor [weak self] in
                    self?.finish(task: task, result: result)
                }
            }
        }
    }

    private func finish(
        task: QueuedTask,
        result: Result<URL, ConversionError>
    ) {
        guard inFlight?.token == task.token else { return }
        let wasCancelled = inFlightCancelled
        inFlightCancelled = false
        progress.removeValue(forKey: task.itemID)
        inFlight = nil
        inFlightVideoHandle = nil
        inFlightImageControl = nil

        if wasCancelled {
            // Do not publish cancelled work. The generated file, if any, stays on disk.
            runNextIfIdle(); return
        }
        switch result {
        case .success(let url):
            completed.send((url, task.shelfID))
        case .failure(let err):
            failed.send(err)
        }
        runNextIfIdle()
    }
}
