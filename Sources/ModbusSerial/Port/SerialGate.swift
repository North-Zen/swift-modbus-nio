// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 North-Zen contributors (fork modification; original project copyright Petro Rovenskyi)
// Modified by North-Zen contributors: new file (fork), see FORK.md.

import Synchronization

/// A FIFO async mutex with cancellable waiters (same design as `FIFOGate` in ModbusKit).
///
/// `SerialPortActor.transaction` awaits several times (flush, write, T3.5 sleep, read). An actor is reentrant at each
/// `await`, so two concurrent callers interleaved their writes and reads on the one wire. The gate makes one
/// transaction own the line from flush to the end of the read.
final class SerialGate: Sendable {
    private struct State {
        var busy = false
        var nextID: UInt64 = 0
        var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
    }

    private let state = Mutex(State())

    /// Waits for the gate. Throws `CancellationError` if the task is cancelled while waiting.
    func acquire() async throws {
        let id = state.withLock { s -> UInt64 in s.nextID &+= 1; return s.nextID }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let outcome: Int = state.withLock { s in
                    if Task.isCancelled { return 2 }
                    if !s.busy { s.busy = true; return 1 }
                    s.waiters.append((id, continuation))
                    return 0
                }
                if outcome == 1 { continuation.resume() }
                if outcome == 2 { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let removed: CheckedContinuation<Void, any Error>? = state.withLock { s in
                guard let i = s.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return s.waiters.remove(at: i).continuation
            }
            removed?.resume(throwing: CancellationError())
        }
    }

    /// Hands the gate to the next waiter, or opens it.
    func release() {
        let next: CheckedContinuation<Void, any Error>? = state.withLock { s in
            if s.waiters.isEmpty { s.busy = false; return nil }
            return s.waiters.removeFirst().continuation
        }
        next?.resume()
    }
}
