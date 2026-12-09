// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 North-Zen contributors (fork modification; original project copyright Petro Rovenskyi)

import Foundation
import NIOConcurrencyHelpers
@testable import ModbusKit
import Testing

/// The TCP client against a scripted slave over a real socket: concurrency, timeouts, framing, exceptions, drops.
@Suite("Modbus TCP client over a socket", .serialized)
struct TCPClientIntegrationTests {
    func client(_ slave: TestSlave, timeout: Duration = .seconds(2), maxInFlight: Int = 1) -> ModbusTCPClient {
        ModbusTCPClient(configuration: ModbusClientConfiguration(
            host: "127.0.0.1", port: slave.port, timeout: timeout, retries: 0, idleTimeout: nil,
            reconnectionStrategy: .disabled,
            pipelining: PipeliningConfiguration(maxInFlight: maxInFlight, requestTimeout: timeout)))
    }

    @Test("Concurrent callers on a serial client each get their own answer")
    func concurrentSerialCallers() async throws {
        let slave = try await TestSlave { _, f in .reply(TestSlave.standard(f), after: .milliseconds(5)) }
        let c = client(slave); try await c.connect()
        let results = try await withThrowingTaskGroup(of: (UInt16, [UInt16]).self) { group in
            for a in 0..<32 as Range<UInt16> {
                group.addTask { (a, try await c.readHoldingRegisters(address: a * 10, count: 2, unitId: 1).registers) }
            }
            var all: [(UInt16, [UInt16])] = []
            for try await r in group { all.append(r) }
            return all
        }
        #expect(results.count == 32)
        for (a, regs) in results { #expect(regs == [a * 10, a * 10 + 1]) }
        await c.close(); await slave.shutdown()
    }

    @Test("A response that arrives after its timeout does not poison the next request")
    func lateResponseIsDiscarded() async throws {
        let slave = try await TestSlave { n, f in
            n == 1 ? .reply(TestSlave.standard(f), after: .milliseconds(400)) : .reply(TestSlave.standard(f))
        }
        let c = client(slave, timeout: .milliseconds(150)); try await c.connect()
        await #expect(throws: ModbusClientError.timeout) { _ = try await c.readHoldingRegisters(address: 7, count: 1, unitId: 1) }
        let second = try await c.readHoldingRegisters(address: 9, count: 1, unitId: 1)
        #expect(second.registers == [9])
        try await Task.sleep(for: .milliseconds(400))                       // the stale frame lands now
        let third = try await c.readHoldingRegisters(address: 11, count: 1, unitId: 1)
        #expect(third.registers == [11])
        await c.close(); await slave.shutdown()
    }

    @Test("A hung device times out every caller; none waits forever")
    func hungDeviceTimesOut() async throws {
        let slave = try await TestSlave { _, _ in .ignore }
        let c = client(slave, timeout: .milliseconds(200)); try await c.connect()
        let t0 = ContinuousClock.now
        let outcomes = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<4 { group.addTask { (try? await c.readHoldingRegisters(address: 0, count: 1, unitId: 1)) == nil } }
            var failed = 0
            for await f in group where f { failed += 1 }
            return failed
        }
        #expect(outcomes == 4)
        #expect(ContinuousClock.now - t0 < .seconds(3))
        await c.close(); await slave.shutdown()
    }

    @Test("A response split into single bytes is reassembled")
    func partialFrames() async throws {
        let slave = try await TestSlave { _, f in .reply(TestSlave.standard(f), chunk: 1) }
        let c = client(slave); try await c.connect()
        let r = try await c.readHoldingRegisters(address: 20, count: 3, unitId: 1)
        #expect(r.registers == [20, 21, 22])
        await c.close(); await slave.shutdown()
    }

    @Test("An exception response is reported and the connection stays usable")
    func exceptionResponse() async throws {
        let slave = try await TestSlave { _, f in .reply(TestSlave.standard(f)) }
        let c = client(slave); try await c.connect()
        await #expect(throws: ModbusClientError.modbusException(.illegalDataAddress)) {
            _ = try await c.readHoldingRegisters(address: 1000, count: 1, unitId: 1)
        }
        #expect(try await c.readHoldingRegisters(address: 1, count: 1, unitId: 1).registers == [1])
        await c.close(); await slave.shutdown()
    }

    @Test("A connection dropped mid-request fails the request quickly")
    func connectionDropped() async throws {
        let slave = try await TestSlave { _, _ in .close }
        let c = client(slave, timeout: .seconds(5)); try await c.connect()
        let t0 = ContinuousClock.now
        await #expect(throws: ModbusClientError.self) { _ = try await c.readHoldingRegisters(address: 0, count: 1, unitId: 1) }
        #expect(ContinuousClock.now - t0 < .seconds(2))
        await c.close(); await slave.shutdown()
    }

    @Test("A frame with a wrong protocol id or an impossible length fails the request without hanging")
    func malformedFrames() async throws {
        for bad: [UInt8] in [[0, 1, 0, 9, 0, 3, 1, 3, 2, 0, 0], [0, 1, 0, 0, 0, 0, 1], [0, 1, 0, 0, 0xFF, 0xFF, 1, 3]] {
            let slave = try await TestSlave { _, _ in .reply(bad) }
            let c = client(slave, timeout: .seconds(5)); try await c.connect()
            let t0 = ContinuousClock.now
            await #expect(throws: ModbusClientError.self) { _ = try await c.readHoldingRegisters(address: 0, count: 1, unitId: 1) }
            #expect(ContinuousClock.now - t0 < .seconds(2))
            await c.close(); await slave.shutdown()
        }
    }

    @Test("Pipelined requests are matched by transaction id even when answered out of order")
    func pipeliningOutOfOrder() async throws {
        let slave = try await TestSlave { n, f in .reply(TestSlave.standard(f), after: .milliseconds(n == 1 ? 150 : 5)) }
        let c = client(slave, maxInFlight: 4); try await c.connect()
        async let slow = c.readHoldingRegisters(address: 100, count: 1, unitId: 1)
        try await Task.sleep(for: .milliseconds(20))
        async let fast = c.readHoldingRegisters(address: 200, count: 1, unitId: 1)
        #expect(try await fast.registers == [200])
        #expect(try await slow.registers == [100])
        await c.close(); await slave.shutdown()
    }

    @Test("Quantities outside the specification are rejected before any I/O")
    func quantityLimits() async throws {
        let c = ModbusTCPClient(host: "127.0.0.1", port: 1)              // never connected
        for count: UInt16 in [0, 126] {
            await #expect(throws: ModbusClientError.invalidParameter("count must be \(count == 0 ? ">= 1" : "<= 125")")) {
                _ = try await c.readHoldingRegisters(address: 0, count: count, unitId: 1)
            }
        }
        await #expect(throws: ModbusClientError.self) { _ = try await c.readCoils(address: 0, count: 2001, unitId: 1) }
        await #expect(throws: ModbusClientError.self) { _ = try await c.readCoils(address: 0, count: 0, unitId: 1) }
        await #expect(throws: ModbusClientError.self) { _ = try await c.writeMultipleRegisters(address: 0, values: [UInt16](repeating: 1, count: 124), unitId: 1) }
        await #expect(throws: ModbusClientError.self) { _ = try await c.writeMultipleRegisters(address: 0, values: [], unitId: 1) }
        await #expect(throws: ModbusClientError.self) { _ = try await c.writeMultipleCoils(address: 0, values: [Bool](repeating: true, count: 1969), unitId: 1) }
    }

    @Test("After the device drops the connection, the next request reconnects (strategy .immediate)")
    func reconnectsAfterPeerDrop() async throws {
        let total = NIOLockedValueBox(0)
        let slave = try await TestSlave { _, f in
            let n = total.withLockedValue { $0 += 1; return $0 }
            return n == 1 ? .close : .reply(TestSlave.standard(f))
        }
        let c = ModbusTCPClient(configuration: ModbusClientConfiguration(
            host: "127.0.0.1", port: slave.port, timeout: .seconds(2), retries: 0, idleTimeout: nil,
            reconnectionStrategy: .immediate,
            pipelining: PipeliningConfiguration(maxInFlight: 1, requestTimeout: .seconds(2))))
        try await c.connect()
        await #expect(throws: ModbusClientError.self) { _ = try await c.readHoldingRegisters(address: 0, count: 1, unitId: 1) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!c.isConnected)   // the client must notice that the peer closed the connection
        let r = try await c.readHoldingRegisters(address: 3, count: 1, unitId: 1)
        #expect(r.registers == [3])
        await c.close(); await slave.shutdown()
    }

    @Test("With reconnection disabled, a dropped connection reports notConnected on the next request")
    func noReconnectWhenDisabled() async throws {
        let total = NIOLockedValueBox(0)
        let slave = try await TestSlave { _, f in
            let n = total.withLockedValue { $0 += 1; return $0 }
            return n == 1 ? .close : .reply(TestSlave.standard(f))
        }
        let c = client(slave); try await c.connect()
        await #expect(throws: ModbusClientError.self) { _ = try await c.readHoldingRegisters(address: 0, count: 1, unitId: 1) }
        try await Task.sleep(for: .milliseconds(50))
        await #expect(throws: ModbusClientError.notConnected) { _ = try await c.readHoldingRegisters(address: 3, count: 1, unitId: 1) }
        await c.close(); await slave.shutdown()
    }
}
