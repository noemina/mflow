import Foundation
import MFlowCore
import os

/// Keeps a named file readable until the last consumer has finished with it.
final class AttachmentOriginalLease: Sendable {
    let url: URL
    private let cleanup: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    init(url: URL, cleanup: @escaping @Sendable () -> Void) {
        self.url = url
        self.cleanup = OSAllocatedUnfairLock(initialState: cleanup)
    }

    func release() {
        let action = cleanup.withLock { stored in
            let action = stored
            stored = nil
            return action
        }
        action?()
    }

    deinit { release() }
}

/// Each transfer has a private path, including concurrent transfers for different accounts.
final class AttachmentTransferFile: Sendable {
    let url: URL

    init(url: URL) { self.url = url }

    deinit {
        let path = url
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: path) }
    }
}

/// A click can promote the same URLSession task already serving a visible PDF.
final class AttachmentTransferPriority: Sendable {
    private struct State {
        var explicit: Bool
        weak var task: URLSessionTask?
    }
    private let state: OSAllocatedUnfairLock<State>

    init(explicit: Bool) { state = OSAllocatedUnfairLock(initialState: State(explicit: explicit)) }

    func attach(_ task: URLSessionTask) {
        state.withLock {
            $0.task = task
            task.priority = $0.explicit ? URLSessionTask.highPriority : URLSessionTask.lowPriority
        }
    }

    func promote() {
        state.withLock {
            $0.explicit = true
            $0.task?.priority = URLSessionTask.highPriority
        }
    }
}

/// Queued previews disappear as their last visible consumer scrolls away. Explicit opens bypass this queue.
@MainActor
final class AttachmentPreviewQueue {
    private var available = 3
    private var waiting: [(UUID, CheckedContinuation<Void, Error>)] = []

    func enter() async throws {
        try Task.checkCancellation()
        if available > 0 {
            available -= 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting.append((id, $0)) }
        } onCancel: {
            Task { @MainActor in
                if let index = self.waiting.firstIndex(where: { $0.0 == id }) {
                    self.waiting.remove(at: index).1.resume(throwing: CancellationError())
                }
            }
        }
    }

    func leave() {
        if waiting.isEmpty { available += 1 }
        else { waiting.removeFirst().1.resume() }
    }
}
