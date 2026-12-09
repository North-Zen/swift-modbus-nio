// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 North-Zen contributors (fork modification; original project copyright Petro Rovenskyi)

#if TLS

import Crypto
import Foundation
@testable import ModbusKit
import NIOSSL
import Testing
import X509

/// The TLS client against a scripted Modbus/TLS slave. The server certificate is generated here, at test time
/// (throwaway P-256 key, in memory); no key or certificate is stored in the repository.
@Suite("Modbus TLS client over a socket", .serialized)
struct TLSClientIntegrationTests {
    static func makeServerContext() throws -> NIOSSLContext {
        let key = P256.Signing.PrivateKey()
        let name = try DistinguishedName { CommonName("localhost") }
        let now = Date()
        let cert = try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: .init(key.publicKey),
            notValidBefore: now.addingTimeInterval(-3600),
            notValidAfter: now.addingTimeInterval(3600),
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: nil))
            },
            issuerPrivateKey: .init(key))
        let nioCert = try NIOSSLCertificate(bytes: Array(try cert.serializeAsPEM().pemString.utf8), format: .pem)
        let nioKey = try NIOSSLPrivateKey(bytes: Array(key.pemRepresentation.utf8), format: .pem)
        let config = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(nioCert)], privateKey: .privateKey(nioKey))
        return try NIOSSLContext(configuration: config)
    }

    func client(_ slave: TestSlave, timeout: Duration = .seconds(3)) -> ModbusTLSClient {
        ModbusTLSClient(
            configuration: ModbusClientConfiguration(
                host: "127.0.0.1", port: slave.port, timeout: timeout, retries: 0, idleTimeout: nil,
                reconnectionStrategy: .disabled),
            tlsConfiguration: .makeInsecureClientConfiguration())
    }

    @Test("A single read works over TLS")
    func singleRead() async throws {
        let slave = try await TestSlave(sslContext: Self.makeServerContext()) { _, f in .reply(TestSlave.standard(f)) }
        defer { Task { await slave.shutdown() } }
        let c = client(slave)
        try await c.connect()
        let r = try await c.readHoldingRegisters(address: 7, count: 3, unitId: 1)
        #expect(r.registers == [7, 8, 9])
        await c.close()
    }

    @Test("Concurrent callers on a serial TLS client each get their own answer (FIFO gate)")
    func concurrentSerialCallers() async throws {
        let slave = try await TestSlave(sslContext: Self.makeServerContext()) { _, f in
            .reply(TestSlave.standard(f), after: .milliseconds(5))
        }
        defer { Task { await slave.shutdown() } }
        let c = client(slave)
        try await c.connect()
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
        await c.close()
    }

    @Test("A hung device times out the caller, the next request still works")
    func timeoutThenRecover() async throws {
        let slave = try await TestSlave(sslContext: Self.makeServerContext()) { n, f in
            n == 1 ? .ignore : .reply(TestSlave.standard(f))
        }
        defer { Task { await slave.shutdown() } }
        let c = client(slave, timeout: .milliseconds(300))
        try await c.connect()
        await #expect(throws: ModbusClientError.timeout) {
            _ = try await c.readHoldingRegisters(address: 1, count: 1, unitId: 1)
        }
        let r = try await c.readHoldingRegisters(address: 5, count: 1, unitId: 1)
        #expect(r.registers == [5])
        await c.close()
    }
}

#endif
