// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 North-Zen contributors (fork modification; original project copyright Petro Rovenskyi)

import ModbusCore
@testable import ModbusKit
import Testing

/// `address + count` must not run past 65535 (North-Zen fork, see FORK.md).
///
/// The clients are never connected: a request that passes local validation fails later with `.notConnected`,
/// a request that is rejected locally fails with `.invalidParameter`. So no network is needed and the tests prove the
/// rejection happens before any I/O.
@Suite("Address range validation")
struct AddressRangeTests {
    enum Outcome: Equatable { case rejected, passedValidation, other(String) }

    static func classify(_ body: () async throws -> Void) async -> Outcome {
        do {
            try await body()
            return .other("succeeded")
        } catch {
            guard let error = error as? ModbusClientError else { return .other("\(error)") }
            switch error {
            case .invalidParameter(let m) where m.contains("65536"): return .rejected
            case .invalidParameter(let m): return .other(m)
            case .notConnected: return .passedValidation
            default: return .other("\(error)")
            }
        }
    }

    static func tcp() -> ModbusTCPClient {
        ModbusTCPClient(configuration: ModbusClientConfiguration(
            host: "127.0.0.1", port: 1, timeout: .milliseconds(100), retries: 0, reconnectionStrategy: .disabled))
    }

    static func udp() -> ModbusUDPClient {
        ModbusUDPClient(transport: MockUDPTransport(), configuration: ModbusUDPClientConfiguration(
            host: "127.0.0.1", port: 502, timeout: .milliseconds(100), retries: 0))
    }

    // address, count, expected rejected
    static let boundaries: [(UInt16, UInt16, Bool)] = [
        (65535, 1, false),   // last register, exactly 65536
        (65535, 2, true),    // 65537
        (65534, 2, false),   // 65536
        (65534, 3, true),
        (65411, 125, false), // 65411 + 125 = 65536
        (65412, 125, true),  // 65537
        (0, 125, false),
        (65535, 125, true),
    ]

    @Test("TCP: read holding/input registers", arguments: boundaries)
    func tcpReadRegisters(address: UInt16, count: UInt16, rejected: Bool) async {
        let c = Self.tcp()
        let expected: Outcome = rejected ? .rejected : .passedValidation
        #expect(await Self.classify { _ = try await c.readHoldingRegisters(address: address, count: count, unitId: 1) } == expected)
        #expect(await Self.classify { _ = try await c.readInputRegisters(address: address, count: count, unitId: 1) } == expected)
    }

    @Test("TCP: read coils/discrete inputs", arguments: [
        (UInt16(65535), UInt16(1), false), (65535, 2, true), (64536, 1000, false), (64537, 1000, true),
        (63536, 2000, false), (63537, 2000, true),
    ])
    func tcpReadBits(address: UInt16, count: UInt16, rejected: Bool) async {
        let c = Self.tcp()
        let expected: Outcome = rejected ? .rejected : .passedValidation
        #expect(await Self.classify { _ = try await c.readCoils(address: address, count: count, unitId: 1) } == expected)
        #expect(await Self.classify { _ = try await c.readDiscreteInputs(address: address, count: count, unitId: 1) } == expected)
    }

    @Test("TCP: write multiple registers/coils", arguments: [
        (UInt16(65535), 1, false), (65535, 2, true), (65413, 123, false), (65414, 123, true), (65414, 122, false),
        (65415, 122, true),
    ])
    func tcpWriteMultiple(address: UInt16, count: Int, rejected: Bool) async {
        let c = Self.tcp()
        let expected: Outcome = rejected ? .rejected : .passedValidation
        #expect(await Self.classify {
            _ = try await c.writeMultipleRegisters(address: address, values: [UInt16](repeating: 1, count: count), unitId: 1)
        } == expected)
        #expect(await Self.classify {
            _ = try await c.writeMultipleCoils(address: address, values: [Bool](repeating: true, count: count), unitId: 1)
        } == expected)
    }

    @Test("TCP: read/write multiple registers checks both ranges")
    func tcpReadWrite() async {
        let c = Self.tcp()
        #expect(await Self.classify {
            _ = try await c.readWriteMultipleRegisters(readAddress: 65535, readCount: 2, writeAddress: 0, writeValues: [1], unitId: 1)
        } == .rejected)
        #expect(await Self.classify {
            _ = try await c.readWriteMultipleRegisters(readAddress: 0, readCount: 1, writeAddress: 65535, writeValues: [1, 2], unitId: 1)
        } == .rejected)
        #expect(await Self.classify {
            _ = try await c.readWriteMultipleRegisters(readAddress: 65535, readCount: 1, writeAddress: 65535, writeValues: [1], unitId: 1)
        } == .passedValidation)
    }

    @Test("Single-register writes at 65535 are valid")
    func singleWrites() async {
        let c = Self.tcp()
        #expect(await Self.classify { _ = try await c.writeSingleRegister(address: 65535, value: 1, unitId: 1) } == .passedValidation)
        #expect(await Self.classify { _ = try await c.writeSingleCoil(address: 65535, value: true, unitId: 1) } == .passedValidation)
    }

    @Test("Count 0 and count above the protocol limit keep their own errors")
    func existingErrorsUnchanged() async {
        let c = Self.tcp()
        #expect(await Self.classify { _ = try await c.readHoldingRegisters(address: 0, count: 0, unitId: 1) } == .other("count must be >= 1"))
        #expect(await Self.classify { _ = try await c.readHoldingRegisters(address: 0, count: 126, unitId: 1) } == .other("count must be <= 125"))
    }

    @Test("UDP: same rule", arguments: boundaries)
    func udpReadRegisters(address: UInt16, count: UInt16, rejected: Bool) async {
        let c = Self.udp()
        let r = await Self.classify { _ = try await c.readHoldingRegisters(address: address, count: count, unitId: 1) }
        if rejected { #expect(r == .rejected) } else { #expect(r != .rejected) }
        let w = await Self.classify {
            _ = try await c.writeMultipleRegisters(address: address, values: [1, 2], unitId: 1)
        }
        if Int(address) + 2 > 65536 { #expect(w == .rejected) } else { #expect(w != .rejected) }
    }

    @Test("UDP: FC 0x17 write part is limited to 121 registers (was checked against 123)")
    func udpReadWriteLimit() async {
        let c = Self.udp()
        let r = await Self.classify {
            _ = try await c.readWriteMultipleRegisters(
                readAddress: 0, readCount: 1, writeAddress: 0, writeValues: [UInt16](repeating: 0, count: 122), unitId: 1)
        }
        #expect(r == .other("write values count must be <= 121"))
    }
}
