// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 Petro Rovenskyi
// Modified by North-Zen contributors (fork): inbox + cancellable, timed wait instead of a single promise
// installed after the send; datagrams from other source addresses are discarded; see FORK.md.

import NIOConcurrencyHelpers
import NIOCore

// MARK: - NIOUDPResponseHandler

/// Channel handler for UDP response handling.
///
/// Receives `AddressedEnvelope<ByteBuffer>` from the UDP socket. Datagrams that arrive while nobody waits are kept in a
/// small bounded inbox (upstream dropped them, so a reply that beat the receive call turned into a timeout), and the
/// waiter is an `EventLoopPromise` that can be cancelled and timed out without leaking (upstream's task-group timeout
/// never finished while the future was pending).
final class NIOUDPResponseHandler: ChannelInboundHandler, @unchecked Sendable {
    // MARK: Internal

    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias OutboundOut = AddressedEnvelope<ByteBuffer>

    /// - Parameter expectedRemote: when set, datagrams from any other source address or port are discarded.
    ///   The socket is unconnected, so without this check anyone who can reach the ephemeral port and guess the
    ///   transaction id could answer in the device's place.
    init(expectedRemote: SocketAddress? = nil) {
        self.expectedRemote = expectedRemote
    }

    /// Maximum datagrams kept while nobody waits (oldest dropped first).
    static let inboxLimit = 32

    /// Returns the next datagram, waiting at most `timeout`.
    ///
    /// - Throws: `UDPTransportError.timeout`, `.notBound` if the channel closed, `CancellationError` on task cancellation.
    func receive(on eventLoop: EventLoop, timeout: Duration) async throws -> [UInt8] {
        let promise = eventLoop.makePromise(of: [UInt8].self)
        let (ready, id): ([UInt8]?, UInt64) = lock.withLock {
            if closed { return (nil, 0) }
            if !inbox.isEmpty { return (inbox.removeFirst(), 0) }
            nextID &+= 1
            let previous = waiter
            waiter = (nextID, promise)
            previous?.promise.fail(CancellationError())
            return (nil, nextID)
        }
        if let ready {
            promise.succeed(ready) // completes the promise we created but did not install
            return ready
        }
        if id == 0 {
            promise.fail(UDPTransportError.notBound)
            throw UDPTransportError.notBound
        }

        let nanos = timeout.components.seconds * 1_000_000_000 + timeout.components.attoseconds / 1_000_000_000
        let timer = eventLoop.scheduleTask(in: .nanoseconds(max(nanos, 0))) { [self] in
            clearWaiter(id: id)?.fail(UDPTransportError.timeout)
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await promise.futureResult.get()
        } onCancel: {
            clearWaiter(id: id)?.fail(CancellationError())
        }
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        let envelope = unwrapInboundIn(data)
        if let expectedRemote, envelope.remoteAddress != expectedRemote {
            return // not from the device we talk to
        }
        var buffer = envelope.data

        guard let bytes = buffer.readBytes(length: buffer.readableBytes) else {
            return
        }

        let promise: EventLoopPromise<[UInt8]>? = lock.withLock {
            if let w = waiter {
                waiter = nil
                return w.promise
            }
            inbox.append(bytes)
            if inbox.count > Self.inboxLimit { inbox.removeFirst(inbox.count - Self.inboxLimit) }
            return nil
        }
        promise?.succeed(bytes)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        failWaiter(error)
        context.close(promise: nil)
    }

    func channelInactive(context _: ChannelHandlerContext) {
        lock.withLock { closed = true }
        failWaiter(UDPTransportError.notBound)
    }

    // MARK: Private

    private let expectedRemote: SocketAddress?
    private var inbox: [[UInt8]] = []
    private var waiter: (id: UInt64, promise: EventLoopPromise<[UInt8]>)?
    private var nextID: UInt64 = 0
    private var closed = false
    private let lock = NIOLock()

    private func clearWaiter(id: UInt64) -> EventLoopPromise<[UInt8]>? {
        lock.withLock {
            guard let w = waiter, w.id == id else { return nil }
            waiter = nil
            return w.promise
        }
    }

    private func failWaiter(_ error: Error) {
        let w = lock.withLock { () -> EventLoopPromise<[UInt8]>? in
            let w = waiter?.promise
            waiter = nil
            return w
        }
        w?.fail(error)
    }
}
