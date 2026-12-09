// swift-tools-version: 6.2
// Modified by North-Zen contributors (fork): package name is swift-modbus-nio, see FORK.md

import PackageDescription

let package = Package(
    name: "swift-modbus-nio",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .macCatalyst(.v18),
        .tvOS(.v18),
        .watchOS(.v11),
        .visionOS(.v2),
    ],
    products: [
        .library(name: "ModbusCore", targets: ["ModbusCore"]),
        .library(name: "ModbusKit", targets: ["ModbusKit"]),
        .library(name: "ModbusSerial", targets: ["ModbusSerial"]),
    ],
    // North-Zen fork: TLS (and with it swift-nio-ssl) is a trait. Default is ON, as upstream; a TCP-only consumer
    // writes `.package(url: ..., traits: [])`.
    traits: [
        .trait(name: "TLS", description: "Modbus/TCP over TLS (pulls swift-nio-ssl)"),
        .default(enabledTraits: ["TLS"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.91.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.36.0"),   // only linked with the TLS trait
        // Test-only (TLS trait): generate a throwaway self-signed certificate at test time, no keys in the repository.
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.10.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.9.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.7.1"),
        .package(url: "https://github.com/apple/swift-metrics.git", from: "2.7.1"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.9.1"),
    ],
    targets: [
        // MARK: - ModbusCore (Zero Dependencies)

        // Protocol primitives: PDU builders/parsers, CRC-16, RTU framing
        .target(name: "ModbusCore"),

        // MARK: - ModbusKit (SwiftNIO TCP/TLS/UDP)

        // Async/await clients for Modbus TCP, TLS, and UDP
        .target(
            name: "ModbusKit",
            dependencies: [
                "ModbusCore",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(traits: ["TLS"])),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Metrics", package: "swift-metrics"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            ],
        ),

        // MARK: - ModbusSerial (POSIX Serial RTU/ASCII)

        // Async/await clients for Serial RTU and ASCII (no SwiftNIO)
        .target(
            name: "ModbusSerial",
            dependencies: [
                "ModbusCore",
                .product(name: "Logging", package: "swift-log"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            ],
        ),

        // MARK: - Tests

        .testTarget(
            name: "ModbusCoreTests",
            dependencies: ["ModbusCore"],
        ),
        .testTarget(
            name: "ModbusKitTests",
            dependencies: [
                "ModbusKit",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(traits: ["TLS"])),
                .product(name: "X509", package: "swift-certificates", condition: .when(traits: ["TLS"])),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(traits: ["TLS"])),
            ],
        ),
        .testTarget(
            name: "ModbusSerialTests",
            dependencies: ["ModbusSerial"],
        ),
    ],
)
