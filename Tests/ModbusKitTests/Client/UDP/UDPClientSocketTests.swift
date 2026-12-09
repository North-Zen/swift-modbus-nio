// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 North-Zen contributors (fork modification; original project copyright Petro Rovenskyi)

import Foundation
@testable import ModbusKit
import NIOCore
import NIOPosix
import Testing

/// A scriptable in-process Modbus/UDP slave on 127.0.0.1.
final class UDPTestSlave: @unchecked Sendable {
    enum Action: Sendable {
        case reply([UInt8], after: Duration = .zero)
        case ignore
    }

    let port: Int
    private let channel: Channel
    private let spoofer: Channel?
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    /// - Parameter spoof: when true, every request is first answered from a *second* socket (different source port)
    ///   with a frame whose last data byte is flipped, then the real reply follows from the slave's own socket.
    init(spoof: Bool = false, respond: @escaping @Sendable (Int, [UInt8]) -> Action) async throws {
        if spoof {
            spoofer = try await DatagramBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        } else {
            spoofer = nil
        }
        channel = try await DatagramBootstrap(group: group)
            .channelInitializer { [spoofer] ch in ch.pipeline.addHandler(Handler(respond: respond, spoofer: spoofer)) }
            .bind(host: "127.0.0.1", port: 0).get()
        port = channel.localAddress?.port ?? 0
    }

    func shutdown() async {
        try? await spoofer?.close()
        try? await channel.close()
        try? await group.shutdownGracefully()
    }

    private final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = AddressedEnvelope<ByteBuffer>
        let respond: @Sendable (Int, [UInt8]) -> Action
        let spoofer: Channel?
        var count = 0
        init(respond: @escaping @Sendable (Int, [UInt8]) -> Action, spoofer: Channel?) {
            self.respond = respond
            self.spoofer = spoofer
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var env = unwrapInboundIn(data)
            let frame = env.data.readBytes(length: env.data.readableBytes) ?? []
            count += 1
            guard case let .reply(bytes, after) = respond(count, frame) else { return }
            if let spoofer {
                var fake = bytes
                fake[fake.count - 1] ^= 0xFF
                var fb = spoofer.allocator.buffer(capacity: fake.count)
                fb.writeBytes(fake)
                spoofer.writeAndFlush(AddressedEnvelope(remoteAddress: env.remoteAddress, data: fb), promise: nil)
            }
            let ns = after.components.seconds * 1_000_000_000 + after.components.attoseconds / 1_000_000_000
            let remote = env.remoteAddress
            let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
            context.eventLoop.scheduleTask(in: .nanoseconds(ns)) {
                let ctx = bound.value
                var buf = ctx.channel.allocator.buffer(capacity: bytes.count)
                buf.writeBytes(bytes)
                ctx.writeAndFlush(NIOAny(AddressedEnvelope(remoteAddress: remote, data: buf)), promise: nil)
            }
        }
    }
}

/// The UDP client against a scripted slave over a real socket.
@Suite("Modbus UDP client over a socket", .serialized)
struct UDPClientSocketTests {
    func client(_ slave: UDPTestSlave, timeout: Duration = .seconds(2)) -> ModbusUDPClient {
        ModbusUDPClient(configuration: ModbusUDPClientConfiguration(
            host: "127.0.0.1", port: slave.port, timeout: timeout, retries: 0))
    }

    @Test("A read round-trips over a real UDP socket")
    func singleRead() async throws {
        let slave = try await UDPTestSlave { _, f in .reply(TestSlave.standard(f)) }
        let c = client(slave)
        try await c.connect()
        let r = try await c.readHoldingRegisters(address: 4, count: 3, unitId: 1)
        #expect(r.registers == [4, 5, 6])
        await c.close()
        await slave.shutdown()
    }

    @Test("An exception response is reported")
    func exception() async throws {
        let slave = try await UDPTestSlave { _, f in .reply(TestSlave.standard(f)) }
        let c = client(slave)
        try await c.connect()
        await #expect(throws: ModbusClientError.self) {
            _ = try await c.readHoldingRegisters(address: 2000, count: 1, unitId: 1)
        }
        await c.close()
        await slave.shutdown()
    }

    @Test("A datagram from another source port is discarded; the device's own reply is used")
    func spoofedSourceIsIgnored() async throws {
        let slave = try await UDPTestSlave(spoof: true) { _, f in .reply(TestSlave.standard(f), after: .milliseconds(100)) }
        let c = client(slave)
        try await c.connect()
        for i in 0..<5 as Range<UInt16> {
            let r = try await c.readHoldingRegisters(address: i * 4, count: 2, unitId: 1)
            #expect(r.registers == [i * 4, i * 4 + 1])
        }
        await c.close()
        await slave.shutdown()
    }

    @Test("A silent slave yields .timeout within the configured time, not a hang")
    func silentSlaveTimesOut() async throws {
        let slave = try await UDPTestSlave { _, _ in .ignore }
        let c = client(slave, timeout: .milliseconds(300))
        try await c.connect()
        let start = ContinuousClock.now
        let outcome = await withTaskGroup(of: String.self) { group in
            group.addTask {
                do { _ = try await c.readHoldingRegisters(address: 0, count: 1, unitId: 1); return "ok" } catch { return "\(error)" }
            }
            group.addTask { try? await Task.sleep(for: .seconds(5)); return "HANG" }
            let first = await group.next() ?? "none"
            group.cancelAll()
            return first
        }
        #expect(outcome == "timeout")
        #expect(ContinuousClock.now - start < .seconds(3))
        await c.close()
        await slave.shutdown()
    }

    @Test("Concurrent callers each get their own answer")
    func concurrentCallers() async throws {
        let slave = try await UDPTestSlave { _, f in .reply(TestSlave.standard(f), after: .milliseconds(5)) }
        let c = client(slave)
        try await c.connect()
        let results = try await withThrowingTaskGroup(of: (UInt16, [UInt16]).self) { group in
            for a in 0..<16 as Range<UInt16> {
                group.addTask { (a, try await c.readHoldingRegisters(address: a * 10, count: 2, unitId: 1).registers) }
            }
            var all: [(UInt16, [UInt16])] = []
            for try await r in group { all.append(r) }
            return all
        }
        #expect(results.count == 16)
        for (a, regs) in results { #expect(regs == [a * 10, a * 10 + 1]) }
        await c.close()
        await slave.shutdown()
    }

    @Test("A reply that arrives immediately is not lost (response before the receive call)")
    func immediateReplies() async throws {
        let slave = try await UDPTestSlave { _, f in .reply(TestSlave.standard(f)) }
        let c = client(slave, timeout: .seconds(1))
        try await c.connect()
        for i in 0..<200 as Range<UInt16> {
            let r = try await c.readHoldingRegisters(address: i, count: 1, unitId: 1)
            #expect(r.registers == [i])
        }
        await c.close()
        await slave.shutdown()
    }

    @Test("A late reply to a timed-out request does not poison the next request")
    func staleReply() async throws {
        let slave = try await UDPTestSlave { n, f in
            n == 1 ? .reply(TestSlave.standard(f), after: .milliseconds(500)) : .reply(TestSlave.standard(f))
        }
        let c = client(slave, timeout: .milliseconds(200))
        try await c.connect()
        await #expect(throws: ModbusClientError.timeout) {
            _ = try await c.readHoldingRegisters(address: 1, count: 1, unitId: 1)
        }
        try await Task.sleep(for: .milliseconds(450))   // stale reply for request 1 arrives now
        let r = try await c.readHoldingRegisters(address: 9, count: 1, unitId: 1)
        #expect(r.registers == [9])
        await c.close()
        await slave.shutdown()
    }

    @Test("A stale reply that arrives while the next request waits is discarded, not reported as a mismatch")
    func staleReplyDuringNextRequest() async throws {
        let slave = try await UDPTestSlave { n, f in
            n == 1 ? .reply(TestSlave.standard(f), after: .milliseconds(800))
                   : .reply(TestSlave.standard(f), after: .milliseconds(400))
        }
        let c = client(slave, timeout: .milliseconds(600))
        try await c.connect()
        await #expect(throws: ModbusClientError.timeout) {
            _ = try await c.readHoldingRegisters(address: 1, count: 1, unitId: 1)
        }
        // request 1's reply lands at 800 ms, inside request 2's window (600..1200 ms); request 2's own reply at ~1000 ms
        let r = try await c.readHoldingRegisters(address: 9, count: 1, unitId: 1)
        #expect(r.registers == [9])
        await c.close()
        await slave.shutdown()
    }
}
