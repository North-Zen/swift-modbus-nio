// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 North-Zen contributors (fork modification; original project copyright Petro Rovenskyi)

import ModbusCore
import Testing

@Suite("ModbusLimits.addressRangeViolation")
struct AddressRangeViolationTests {
    @Test("Boundaries")
    func boundaries() {
        #expect(ModbusLimits.addressRangeViolation(address: 65535, count: 1) == nil)
        #expect(ModbusLimits.addressRangeViolation(address: 65535, count: 0) == nil)
        #expect(ModbusLimits.addressRangeViolation(address: 65535, count: 2) != nil)
        #expect(ModbusLimits.addressRangeViolation(address: 0, count: 65536) == nil)
        #expect(ModbusLimits.addressRangeViolation(address: 1, count: 65536) != nil)
        #expect(ModbusLimits.addressRangeViolation(address: 0, count: -1) != nil)
        #expect(ModbusLimits.addressRangeViolation(address: 0, count: Int.max) != nil)
    }
}
