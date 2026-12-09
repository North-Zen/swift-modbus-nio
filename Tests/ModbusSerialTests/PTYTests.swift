// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 North-Zen contributors (fork modification; original project copyright Petro Rovenskyi)

import Foundation
import ModbusCore
@testable import ModbusSerial
import Testing

/// A scripted RTU slave on the master side of a pseudo-terminal. The client opens the slave side through the real
/// `POSIXSerialPort` (termios, blocking reads), so this exercises the POSIX code that the mock port does not.
final class PTYSlave: @unchecked Sendable {
    let slavePath: String
    private let master: Int32
    private let running = NSLock()
    private var stop = false
    private var thread: Thread?

    /// `respond(index, frame)` returns the bytes to write back (nil: stay silent).
    /// `drain: false` never reads the master side, so the slave side's output buffer fills up (a stuck device).
    init(drain: Bool = true, respond: @escaping @Sendable (Int, [UInt8]) -> [UInt8]?) throws {
        #if os(Linux)
        // glibc's posix_openpt family is not exported to Swift: use /dev/ptmx and the Linux ioctls directly
        // (TIOCSPTLCK = 0x40045431, TIOCGPTN = 0x80045430, identical on x86_64 and aarch64).
        master = open("/dev/ptmx", O_RDWR | O_NOCTTY)
        var unlock: Int32 = 0
        var index: UInt32 = 0
        guard master >= 0, ioctl(master, numericCast(0x4004_5431), &unlock) == 0,
              ioctl(master, numericCast(0x8004_5430), &index) == 0
        else { throw PTYError.unavailable }
        slavePath = "/dev/pts/\(index)"
        #else
        master = posix_openpt(O_RDWR | O_NOCTTY)
        guard master >= 0, grantpt(master) == 0, unlockpt(master) == 0, let name = ptsname(master) else {
            throw PTYError.unavailable
        }
        slavePath = String(cString: name)
        #endif
        let fd = master
        let t = Thread { [self] in
            var count = 0
            var pending: [UInt8] = []
            while !isStopped {
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&p, 1, 20) > 0 else { continue }
                var buf = [UInt8](repeating: 0, count: 256)
                let n = read(fd, &buf, buf.count)
                if n <= 0 { continue }
                pending += buf[0 ..< n]
                // RTU requests handled here are FC03/FC06 (8 bytes) once complete
                while pending.count >= 8 {
                    let frame = Array(pending[0 ..< 8])
                    pending.removeFirst(8)
                    count += 1
                    if let reply = respond(count, frame) { _ = reply.withUnsafeBytes { write(fd, $0.baseAddress, reply.count) } }
                }
            }
        }
        thread = t
        if drain { t.start() }
    }

    enum PTYError: Error { case unavailable }

    private var isStopped: Bool { running.lock(); defer { running.unlock() }; return stop }

    func shutdown() {
        running.lock(); stop = true; running.unlock()
        Thread.sleep(forTimeInterval: 0.06)
        close(master)
    }

    /// FC03: register i = address + i. Address >= 1000: exception 0x02. FC06: echo.
    static func standard(_ f: [UInt8]) -> [UInt8] {
        let unit = f[0], fc = f[1], address = Int(f[2]) << 8 | Int(f[3])
        if address >= 1000 { return appendModbusCRC([unit, fc | 0x80, 0x02]) }
        if fc == 0x03 {
            let qty = Int(f[4]) << 8 | Int(f[5])
            var body: [UInt8] = []
            for i in 0 ..< qty { let v = UInt16(truncatingIfNeeded: address + i); body += [UInt8(v >> 8), UInt8(v & 0xFF)] }
            return appendModbusCRC([unit, fc, UInt8(body.count)] + body)
        }
        return Array(f)
    }
}

@Suite("RTU client over a pseudo-terminal", .serialized)
struct PTYTests {
    func config(_ path: String, timeout: Duration = .milliseconds(500)) -> RTUClientConfiguration {
        RTUClientConfiguration(
            serialConfiguration: SerialConfiguration(
                port: path, baudRate: .b9600, parity: .none, stopBits: .one, dataBits: .eight, timeout: timeout),
            retries: 0)
    }

    @Test("write() to a port nobody drains throws .writeTimeout within the deadline instead of blocking")
    func writeTimesOutWhenOutputIsStuck() async throws {
        let slave = try PTYSlave(drain: false) { _, _ in nil }
        defer { slave.shutdown() }
        let port = POSIXSerialPort(path: slave.slavePath)
        try await port.open(configuration: SerialConfiguration(
            port: slave.slavePath, baudRate: .b9600, parity: .none, stopBits: .one, dataBits: .eight,
            timeout: .milliseconds(500)))
        let start = ContinuousClock.now
        let outcome = await withTaskGroup(of: String.self) { group in
            group.addTask {
                do { try await port.write([UInt8](repeating: 0x55, count: 4_000_000), timeout: .milliseconds(500)); return "ok" }
                catch { return "\(error)" }
            }
            group.addTask { try? await Task.sleep(for: .seconds(8)); return "HANG" }
            let first = await group.next() ?? "none"
            group.cancelAll()
            return first
        }
        #expect(outcome == "writeTimeout")
        #expect(ContinuousClock.now - start < .seconds(3))
        await port.close()
    }

    @Test("write() restores blocking mode and still delivers a normal frame")
    func writeRestoresFlags() async throws {
        let slave = try PTYSlave { _, f in PTYSlave.standard(f) }
        defer { slave.shutdown() }
        let port = POSIXSerialPort(path: slave.slavePath)
        try await port.open(configuration: SerialConfiguration(
            port: slave.slavePath, baudRate: .b9600, parity: .none, stopBits: .one, dataBits: .eight,
            timeout: .milliseconds(500)))
        try await port.write(appendModbusCRC([1, 3, 0, 10, 0, 1]), timeout: .seconds(1))
        let reply = try await port.read(maxBytes: 64, timeout: .seconds(1))
        #expect(reply.count >= 5)
        await port.close()
    }

    @Test("FC03 round-trips through the POSIX port")
    func read() async throws {
        let slave = try PTYSlave { _, f in PTYSlave.standard(f) }
        defer { slave.shutdown() }
        let client = ModbusRTUClient(configuration: config(slave.slavePath))
        try await client.connect()
        let r = try await client.readHoldingRegisters(address: 10, count: 3, unitId: 1)
        #expect(r.registers == [10, 11, 12])
        await client.close()
    }

    @Test("Sequential requests keep working and the port can be reopened")
    func sequentialAndReopen() async throws {
        let slave = try PTYSlave { _, f in PTYSlave.standard(f) }
        defer { slave.shutdown() }
        let client = ModbusRTUClient(configuration: config(slave.slavePath))
        try await client.connect()
        for i in 0 ..< 20 as Range<UInt16> {
            let r = try await client.readHoldingRegisters(address: i, count: 1, unitId: 1)
            #expect(r.registers == [i])
        }
        await client.close()
        try await client.connect()
        let r = try await client.readHoldingRegisters(address: 5, count: 1, unitId: 1)
        #expect(r.registers == [5])
        await client.close()
    }

    @Test("Concurrent callers are serialised (no interleaving on the wire)")
    func concurrent() async throws {
        let slave = try PTYSlave { _, f in PTYSlave.standard(f) }
        defer { slave.shutdown() }
        let client = ModbusRTUClient(configuration: config(slave.slavePath, timeout: .seconds(2)))
        try await client.connect()
        let results = try await withThrowingTaskGroup(of: (UInt16, [UInt16]).self) { group in
            for a in 0 ..< 8 as Range<UInt16> {
                group.addTask { (a, try await client.readHoldingRegisters(address: a * 10, count: 2, unitId: 1).registers) }
            }
            var all: [(UInt16, [UInt16])] = []
            for try await r in group { all.append(r) }
            return all
        }
        for (a, regs) in results { #expect(regs == [a * 10, a * 10 + 1]) }
        await client.close()
    }

    @Test("An exception response is reported")
    func exception() async throws {
        let slave = try PTYSlave { _, f in PTYSlave.standard(f) }
        defer { slave.shutdown() }
        let client = ModbusRTUClient(configuration: config(slave.slavePath))
        try await client.connect()
        await #expect(throws: RTUClientError.self) {
            _ = try await client.readHoldingRegisters(address: 2000, count: 1, unitId: 1)
        }
        await client.close()
    }

    @Test("A silent slave times out and a corrupt CRC is rejected, neither hangs")
    func silentAndCorrupt() async throws {
        let slave = try PTYSlave { n, f in
            if n == 1 { return nil }
            if n == 2 { var r = PTYSlave.standard(f); r[r.count - 1] ^= 0xFF; return r }
            return PTYSlave.standard(f)
        }
        defer { slave.shutdown() }
        let client = ModbusRTUClient(configuration: config(slave.slavePath, timeout: .milliseconds(300)))
        try await client.connect()
        await #expect(throws: RTUClientError.self) { _ = try await client.readHoldingRegisters(address: 1, count: 1, unitId: 1) }
        await #expect(throws: RTUClientError.self) { _ = try await client.readHoldingRegisters(address: 1, count: 1, unitId: 1) }
        let r = try await client.readHoldingRegisters(address: 3, count: 1, unitId: 1)
        #expect(r.registers == [3])
        await client.close()
    }

    @Test("Opening a path that is not under /dev is refused")
    func invalidPath() async {
        let client = ModbusRTUClient(configuration: config("/etc/passwd"))
        await #expect(throws: RTUClientError.self) { try await client.connect() }
    }
}
