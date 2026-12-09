<p align="center"><img src="docs/swift.png" width="280" alt="Swift"></p>

<h1 align="center">-ོ Swift Modbus - NIO</h1>

<p align="center"><sub>Not affiliated with Apple. Swift and the Swift logo are trademarks of Apple Inc.</sub></p>

Modbus client library in pure Swift on [SwiftNIO](https://github.com/apple/swift-nio): TCP, TLS, UDP, and Serial RTU/ASCII.

**This is a fork.** It is the North-Zen fork of [3a4oT/modbus-swift](https://github.com/3a4oT/modbus-swift)
(Apache-2.0, copyright Petro Rovenskyi), taken from upstream tag `1.0.2` (commit `7130151`). The fork exists because
the swift-edge-gateway needs a Modbus/TCP client that never blocks a thread in C and that behaves correctly under
concurrent callers, timeouts and dropped connections. Every change is a separate commit so it can be offered back to
upstream. What changed, why, what was measured and what is still wrong: **[FORK.md](FORK.md)**.
The original license and copyright headers are kept ([LICENSE](LICENSE), [NOTICE](NOTICE)); files the fork changed
carry a modification note as Apache-2.0 section 4(b) requires.

## What is tested (and what is not)

| Item | Status |
|------|--------|
| Swift 6.2.4 and 6.4.3 on Linux aarch64 (the official `swift:6.2` and `swift:6.4.3` images) | build and full test run, see FORK.md for the numbers |
| Linux x86_64, macOS, iOS and the other Apple platforms | **not tested by the fork.** `Package.swift` declares macOS 15 / iOS 18 / tvOS 18 / watchOS 11 / visionOS 2 and nothing in the code needs more than `Synchronization.Mutex`, but that is a claim from reading, not a test result |
| Real Modbus devices, interoperability with other Modbus stacks | **not tested** (the upstream pymodbus reference tests were removed from this fork, see FORK.md) |
| Serial: real `termios` code path | tested over a pseudo-terminal on Linux only; real RS-485 hardware not tested |

## Features

- **Pure Swift**, no C targets
- All upstream function codes (CANopen excluded) over TCP/TLS/UDP (SwiftNIO) and Serial RTU/ASCII (POSIX)
- Typed throws, `Span<UInt8>` parsing, `Synchronization.Mutex`
- Observability: swift-log, swift-metrics, ServiceLifecycle
- Fork: serial-mode request serialisation (FIFO gate) for TCP, TLS, UDP and Serial, local `address + count` validation,
  reconnect after the device drops the connection, a `TLS` package trait (so a TCP-only build does not link swift-nio-ssl)

## Products

| Module | Description |
|--------|-------------|
| `ModbusCore` | Zero-dependency PDU builders/parsers and CRC-16 |
| `ModbusKit` | SwiftNIO-based TCP, TLS, UDP clients |
| `ModbusSerial` | POSIX termios-based Serial RTU and ASCII clients |

## Transports

| Transport | Client | Port | Use Case |
|-----------|--------|:----:|----------|
| TCP | `ModbusTCPClient` | 502 | Standard industrial networks |
| TLS | `ModbusTLSClient` | 802 | Secure connections (TLS 1.2+) |
| UDP | `ModbusUDPClient` | 502 | Connectionless, broadcast |
| Serial RTU | `ModbusRTUClient` | — | RS-485/RS-232 binary mode |
| Serial ASCII | `ModbusASCIIClient` | — | RS-485/RS-232 ASCII mode |

## Installation

### Swift Package Manager

```swift
dependencies: [
    .package(url: "https://github.com/3a4oT/modbus-swift.git", from: "1.0.0")
]
```

Then add to your target:

```swift
.target(
    name: "YourApp",
    dependencies: [
        .product(name: "ModbusKit", package: "modbus-swift"),
        // For Serial RTU/ASCII:
        .product(name: "ModbusSerial", package: "modbus-swift"),
        // For PDU builders/parsers only (zero dependencies):
        .product(name: "ModbusCore", package: "modbus-swift"),
    ]
)
```

## Installation

Package name and identity are `swift-modbus-nio` (SwiftPM derives the identity from the URL, so it is the last path
component of the repository URL).

```swift
// Package.swift
dependencies: [
    .package(url: "https://github.com/North-Zen/swift-modbus-nio.git", branch: "main"),   // or revision: "<commit>"
],
targets: [
    .target(
        name: "YourApp",
        dependencies: [
            .product(name: "ModbusKit", package: "swift-modbus-nio"),      // TCP, TLS, UDP clients
            .product(name: "ModbusSerial", package: "swift-modbus-nio"),   // Serial RTU / ASCII
            .product(name: "ModbusCore", package: "swift-modbus-nio"),     // PDU builders/parsers, CRC, zero dependencies
        ]
    ),
]
```

The fork has no version tags yet (upstream's `1.0.2` tag is not in this repository), so depend on a branch or, better
for a production build, pin a `revision:`. A `from:` requirement will not resolve until the fork publishes tags.
`import Logging`, `Metrics` or `ServiceLifecycle` in your own code needs those packages declared in your manifest too.

### Without TLS (`traits: []`)

TLS is the package trait `TLS` and is on by default (as upstream). A consumer that only needs Modbus/TCP, like the
gateway, turns it off so swift-nio-ssl is not linked and `ModbusTLSClient` is not compiled:

```swift
.package(url: "https://github.com/North-Zen/swift-modbus-nio.git", branch: "main", traits: []),
```

Building this package itself without TLS: `swift build --disable-default-traits`.

## Quick Start

### Scoped Client (CLI / Scripts / Tests)

Auto-closes connection when scope exits. Best for one-off operations:

```swift
import ModbusKit

// TCP
let tcpRegisters = try await withModbusTCPClient(host: "192.168.1.100") { client in
    try await client.readHoldingRegisters(address: 0, count: 10, unitId: 1).registers
}

// TLS (needs the default `TLS` trait)
let tlsRegisters = try await withModbusTLSClient(host: "secure.example.com") { client in
    try await client.readHoldingRegisters(address: 0, count: 10, unitId: 1).registers
}

// UDP
let udpRegisters = try await withModbusUDPClient(host: "192.168.1.100") { client in
    try await client.readHoldingRegisters(address: 0, count: 10, unitId: 1).registers
}
```

### Long-Lived Client (Services / Daemons)

For persistent connections with logging, metrics, and ServiceLifecycle integration:

```swift
import Logging
import Metrics
import ModbusKit
import ServiceLifecycle

let logger = Logger(label: "modbus")
let metrics = ModbusMetrics()

let config = ModbusClientConfiguration(
    host: "192.168.1.100",
    port: 502,
    timeout: .seconds(5),
    retries: 3,
    reconnectionStrategy: .exponentialBackoff(
        initialDelay: .seconds(1),
        maxDelay: .seconds(30)
    )
)

let client = ModbusTCPClient(
    configuration: config,
    logger: logger,
    metrics: metrics
)

try await client.connect()
let response = try await client.readHoldingRegisters(address: 0, count: 10, unitId: 1)
print(response.registers)

// Graceful shutdown with ServiceLifecycle
let group = ServiceGroup(
    services: [client],
    gracefulShutdownSignals: [.sigterm, .sigint],
    logger: logger
)
try await group.run()
```

### Serial RTU

```swift
import ModbusSerial

let client = ModbusRTUClient(
    port: "/dev/ttyUSB0",
    baudRate: .b9600,
    parity: .none
)
try await client.connect()
let response = try await client.readHoldingRegisters(address: 0, count: 10, unitId: 1)
await client.close()
```

### Serial RTU with Error Recovery

For USB-to-serial adapters that may disconnect, enable automatic reconnection:

```swift
import ModbusSerial

let config = RTUClientConfiguration(
    serialConfiguration: SerialConfiguration(
        port: "/dev/ttyUSB0",
        baudRate: .b9600,
        parity: .none,
        stopBits: .one,
        dataBits: .eight,
        timeout: .seconds(1)
    ),
    retries: 3,
    errorRecovery: .exponentialBackoff(
        initialDelay: .milliseconds(100),
        maxDelay: .seconds(30)
    ),
    handleLocalEcho: true  // For RS-485 half-duplex adapters
)

let client = ModbusRTUClient(configuration: config)
try await client.connect()
let response = try await client.readHoldingRegisters(address: 0, count: 10, unitId: 1)
await client.close()
```

**Error Recovery Modes:**

| Mode | Description |
|------|-------------|
| `.disabled` | No auto-reconnect (default) |
| `.link(delay:)` | Reconnect after fixed delay (libmodbus style) |
| `.exponentialBackoff(initialDelay:maxDelay:)` | Reconnect with increasing delays |

**`handleLocalEcho`:** Some RS-485 half-duplex adapters echo transmitted bytes back.
Enable this to strip echoed request from response. Symptoms: CRC errors with response
containing your request bytes.

### Serial ASCII

ASCII mode uses hex-encoded frames with LRC checksum. Useful for devices that require
human-readable communication or have noisy serial lines (better error detection per character).

```swift
import ModbusSerial

let client = ModbusASCIIClient(
    port: "/dev/ttyUSB0",
    baudRate: .b9600,
    parity: .even,      // ASCII default per spec
    dataBits: .seven    // ASCII default per spec
)
try await client.connect()
let response = try await client.readHoldingRegisters(address: 0, count: 10, unitId: 1)
await client.close()
```

## Supported Function Codes

| Code | Function | TCP | TLS | UDP | RTU | ASCII |
|------|----------|:---:|:---:|:---:|:---:|:-----:|
| 0x01 | Read Coils | ✓ | ✓ | ✓ | ✓ | ✓ |
| 0x02 | Read Discrete Inputs | ✓ | ✓ | ✓ | ✓ | ✓ |
| 0x03 | Read Holding Registers | ✓ | ✓ | ✓ | ✓ | ✓ |
| 0x04 | Read Input Registers | ✓ | ✓ | ✓ | ✓ | ✓ |
| 0x05 | Write Single Coil | ✓ | ✓ | ✓ | ✓ | ✓ |
| 0x06 | Write Single Register | ✓ | ✓ | ✓ | ✓ | ✓ |
| 0x07 | Read Exception Status | — | — | — | ✓ | — |
| 0x08 | Diagnostics | — | — | — | ✓ | — |
| 0x0B | Get Comm Event Counter | — | — | — | ✓ | — |
| 0x0C | Get Comm Event Log | — | — | — | ✓ | — |
| 0x0F | Write Multiple Coils | ✓ | ✓ | ✓ | ✓ | ✓ |
| 0x10 | Write Multiple Registers | ✓ | ✓ | ✓ | ✓ | ✓ |
| 0x11 | Report Server ID | — | — | — | ✓ | — |
| 0x14 | Read File Record | ✓ | ✓ | ✓ | — | — |
| 0x15 | Write File Record | ✓ | ✓ | ✓ | — | — |
| 0x16 | Mask Write Register | ✓ | ✓ | ✓ | ✓ | ✓ |
| 0x17 | Read/Write Multiple Registers | ✓ | ✓ | ✓ | ✓ | — |
| 0x18 | Read FIFO Queue | ✓ | ✓ | ✓ | ✓ | — |
| 0x2B/0x0E | Device Identification | ✓ | ✓ | ✓ | ✓ | — |

**Notes:**
- FC 0x07, 0x08, 0x0B, 0x0C, 0x11 are Serial Line only per Modbus specification
- FC 0x2B/0x0D (CANopen General Reference) is not implemented — requires proprietary CiA 309-2 spec

## Advanced: Transaction ID Pipelining

> **For 99% of use cases, use serial mode (default).** Pipelining is an advanced
> feature for high-throughput scenarios with devices that explicitly support it.

TCP/TLS clients support Transaction ID pipelining per Modbus TCP spec Section 4.2:

```swift
import ModbusKit

let config = ModbusClientConfiguration(
    host: "192.168.1.100",
    pipelining: .enabled  // maxInFlight: 4
)
let client = ModbusTCPClient(configuration: config)
try await client.connect()

// Concurrent requests
async let r1 = client.readHoldingRegisters(address: 0, count: 10, unitId: 1)
async let r2 = client.readHoldingRegisters(address: 100, count: 10, unitId: 1)
let (result1, result2) = try await (r1, r2)

await client.close()
```

**Caution:** Many industrial devices only support 1 outstanding request per connection.
Test thoroughly with your specific hardware before enabling in production.

## Requirements

- Swift 6.2 or newer (`swift-tools-version: 6.2`; built and tested with 6.2.4 and 6.4.3, see above)
- Platforms declared in `Package.swift`: macOS 15, iOS 18, Mac Catalyst 18, tvOS 18, watchOS 11, visionOS 2, and Linux.
  Only Linux aarch64 is tested by the fork.

## Documentation

- [Architecture](docs/architecture.md) — Module structure and design
- [Testing Guide](docs/testing.md) — Running tests

## Testing

See [Testing Guide](docs/testing.md) for detailed instructions.

## Development

### Setup

```bash
# Install SwiftFormat
brew install swiftformat

```

### Code Style

This project uses [SwiftFormat](https://github.com/nicklockwood/SwiftFormat) with configuration in `.swiftformat`.

```bash
# Format all files
swiftformat .

# Check without modifying
swiftformat . --lint
```

## References

- [Modbus Application Protocol V1.1b3](https://www.modbus.org/file/secure/modbusprotocolspecification.pdf)
- [Modbus/TCP Implementation Guide](https://www.modbus.org/file/secure/messagingimplementationguide.pdf)
- [Modbus Serial Line Protocol V1.02](https://www.modbus.org/file/secure/modbusoverserial.pdf) — RTU/ASCII framing
- [Modbus/TCP Security Protocol](https://www.modbus.org/file/secure/modbussecurityprotocol.pdf)

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE). Original work copyright Petro Rovenskyi; fork modifications copyright North-Zen contributors.
