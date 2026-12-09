// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 Petro Rovenskyi
// Modified by North-Zen contributors (fork): added waitUntilPending, see FORK.md

// Shared test helpers for ResponseHandler tests.

@testable import ModbusKit

/// Suspends until `handler` has a registered serial waiter.
///
/// `async let x = handler.waitForResponse(...)` only schedules a child task; the task may not have installed its
/// promise yet when the test delivers the response. Serial mode drops a response that arrives with no waiter, so
/// without this barrier the test intermittently waits forever (the "ResponseHandlerTests hang"; see FORK.md).
func waitUntilPending(_ handler: ModbusResponseHandler, timeout: Duration = .seconds(10)) async throws {
    let deadline = ContinuousClock.now + timeout
    while handler.pendingCount == 0 {
        if ContinuousClock.now > deadline {
            throw WaitUntilPendingTimeout()
        }
        try await Task.sleep(for: .milliseconds(1))
    }
}

struct WaitUntilPendingTimeout: Error {}

/// Builds a minimal MBAP response frame for testing.
///
/// Format: [Transaction ID (2)] [Protocol ID (2)] [Length (2)] [Unit ID (1)] [PDU...]
func buildMBAPResponse(transactionId: UInt16, unitId: UInt8 = 1, pdu: [UInt8]) -> [UInt8] {
    var frame: [UInt8] = []
    frame.reserveCapacity(7 + pdu.count)

    // Transaction ID (Big Endian)
    frame.append(UInt8(transactionId >> 8))
    frame.append(UInt8(transactionId & 0xFF))

    // Protocol ID (always 0x0000)
    frame.append(0x00)
    frame.append(0x00)

    // Length (Unit ID + PDU)
    let length = UInt16(1 + pdu.count)
    frame.append(UInt8(length >> 8))
    frame.append(UInt8(length & 0xFF))

    // Unit ID
    frame.append(unitId)

    // PDU
    frame.append(contentsOf: pdu)

    return frame
}
