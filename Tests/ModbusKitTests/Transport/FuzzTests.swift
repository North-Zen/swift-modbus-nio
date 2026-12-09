// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 North-Zen contributors (fork modification; original project copyright Petro Rovenskyi)

import NIOCore
import NIOEmbedded
@testable import ModbusKit
import Testing

/// Light fuzzing: random and mutated input may produce errors, never a crash or a hang.
@Suite("Fuzz: decoder and parsers never crash")
struct FuzzTests {
    struct LCG: RandomNumberGenerator {
        var s: UInt64
        mutating func next() -> UInt64 { s = s &* 6364136223846793005 &+ 1442695040888963407; return s }
    }

    @Test("Frame decoder survives random bytes in random chunks")
    func decoderRandomStream() throws {
        var rng = LCG(s: 42)
        for _ in 0..<300 {
            let channel = EmbeddedChannel(handler: ByteToMessageHandler(ModbusFrameDecoder()))
            var total = Int.random(in: 0..<600, using: &rng)
            while total > 0 {
                let n = min(total, Int.random(in: 1...40, using: &rng)); total -= n
                var buf = channel.allocator.buffer(capacity: n)
                for _ in 0..<n { buf.writeInteger(UInt8.random(in: 0...255, using: &rng)) }
                _ = try? channel.writeInbound(buf)
            }
            _ = try? channel.finish()
        }
    }

    @Test("Frame decoder survives mutated valid frames")
    func decoderMutatedFrames() throws {
        var rng = LCG(s: 7)
        let valid: [UInt8] = [0, 1, 0, 0, 0, 7, 1, 3, 4, 0, 1, 0, 2]
        for _ in 0..<500 {
            var bytes = valid
            for _ in 0..<Int.random(in: 1...3, using: &rng) { bytes[Int.random(in: 0..<bytes.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng) }
            if Bool.random(using: &rng) { bytes.removeLast(Int.random(in: 0..<bytes.count, using: &rng)) }
            let channel = EmbeddedChannel(handler: ByteToMessageHandler(ModbusFrameDecoder()))
            var buf = channel.allocator.buffer(capacity: bytes.count); buf.writeBytes(bytes)
            _ = try? channel.writeInbound(buf)
            _ = try? channel.finish()
        }
    }

    @Test("ADU and PDU parsers survive random input")
    func parsersRandomInput() {
        var rng = LCG(s: 99)
        for _ in 0..<2000 {
            let bytes = (0..<Int.random(in: 0..<80, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            _ = try? parseModbusTCPADU(bytes, expectedTransactionId: 1, expectedUnitId: 1)
            _ = try? parseReadRegistersPDU(bytes)
            _ = try? parseReadRegistersPDU(bytes, expectedFunction: ModbusFunctionCode.readInputRegisters)
            _ = try? parseMBAPHeader(bytes)
        }
    }
}
