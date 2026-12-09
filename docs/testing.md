# Testing Guide

North-Zen fork: every test is Swift and runs without Docker or any external server.

## Test Categories

| Category | Description |
|----------|-------------|
| Unit | PDU parsing, CRC/LRC, framing, client configuration and state |
| Scripted slave (TCP) | `Tests/ModbusKitTests/Client/TCP/TestSlave.swift`: in-process SwiftNIO server on 127.0.0.1 with scripted replies (split frames, delays, drops, bad frames) |
| Mock transport | UDP client over `MockUDPTransport`, Serial clients over `MockSerialPort` |

## Running

```bash
swift test
swift test --filter ModbusCoreTests
swift test --filter ModbusKitTests
swift test --disable-default-traits    # no TLS trait: TLS tests are compiled out
```

## Not covered

Interoperability against a third-party reference implementation (the upstream pymodbus server tests were removed from
this fork, see `FORK.md`). Real devices are the remaining check.
