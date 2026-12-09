// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 Petro Rovenskyi
// Modified by North-Zen contributors: new file (fork), see FORK.md.

import NIOConcurrencyHelpers

/// A FIFO async mutex: at most one holder; waiters queue in order and can be cancelled.
///
/// Serial mode of the TCP client needs it: one request on the wire at a time, however many tasks call in.
final class FIFOGate: @unchecked Sendable {
    private let lock = NIOLock()
    private var busy = false
    private var nextID: UInt64 = 0
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []

    /// Waits for the gate. Throws `CancellationError` if the task is cancelled while waiting.
    func acquire() async throws {
        let id = lock.withLock { () -> UInt64 in nextID &+= 1; return nextID }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let outcome: Int = lock.withLock {
                    if Task.isCancelled { return 2 }
                    if !busy { busy = true; return 1 }
                    waiters.append((id, continuation))
                    return 0
                }
                if outcome == 1 { continuation.resume() }
                if outcome == 2 { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let removed: CheckedContinuation<Void, any Error>? = lock.withLock {
                guard let i = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: i).continuation
            }
            removed?.resume(throwing: CancellationError())
        }
    }

    /// Hands the gate to the next waiter, or opens it.
    func release() {
        let next: CheckedContinuation<Void, any Error>? = lock.withLock {
            if waiters.isEmpty { busy = false; return nil }
            return waiters.removeFirst().continuation
        }
        next?.resume()
    }
}
