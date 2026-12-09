// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 Petro Rovenskyi
// Modified by North-Zen contributors (fork): see FORK.md

#if TLS   // North-Zen fork: gated by the `TLS` package trait (see FORK.md)

import Logging
import Metrics
import NIOCore
import NIOPosix
import NIOSSL
import ServiceLifecycle
import Synchronization

// MARK: - ModbusTLSClient

/// Modbus TCP/TLS client implementation (port 802).
///
/// Implements MODBUS/TCP Security Protocol Specification for encrypted
/// communication using TLS 1.2+. Thread-safe async client using `Mutex`
/// for request serialization.
///
/// ## Protocol
///
/// Per MODBUS/TCP Security specification:
/// - Default port: 802 (IANA registered)
/// - TLS 1.2 minimum required
/// - X.509v3 certificate authentication
/// - Standard MBAP framing over TLS tunnel
///
/// ## Usage
///
/// **Basic connection (system trust roots):**
/// ```swift
/// let client = ModbusTLSClient(host: "192.168.1.100")
/// try await client.connect()
///
/// let response = try await client.readHoldingRegisters(address: 0, count: 10)
/// print(response.registers)
///
/// await client.close()
/// ```
///
/// **Custom CA certificate:**
/// ```swift
/// var tlsConfig = ModbusTLSConfiguration.makeClientConfiguration()
/// tlsConfig.trustRoots = .file("/path/to/ca.pem")
///
/// let client = ModbusTLSClient(host: "192.168.1.100", tlsConfiguration: tlsConfig)
/// ```
///
/// **Development (insecure, self-signed cert):**
/// ```swift
/// let tlsConfig = ModbusTLSConfiguration.makeInsecureClientConfiguration()
/// let client = ModbusTLSClient(host: "192.168.1.100", tlsConfiguration: tlsConfig)
/// ```
///
/// Reference: pymodbus `AsyncModbusTlsClient`, tokio-modbus TLS support
public final class ModbusTLSClient: ModbusClient, MBAPTransport, @unchecked Sendable {
    // MARK: Lifecycle

    /// Creates a Modbus TLS client.
    ///
    /// - Parameters:
    ///   - host: Hostname or IP address
    ///   - port: TLS port (default: 802 per Modbus/TCP Security spec)
    ///   - timeout: Connection and read timeout (default: 3 seconds)
    ///   - tlsConfiguration: TLS settings (default: secure client config)
    ///   - logger: Optional logger for debugging
    ///   - metrics: Optional metrics for observability
    public init(
        host: String,
        port: Int = ModbusTLSDefaultPort,
        timeout: Duration = .seconds(3),
        tlsConfiguration: ModbusTLSConfiguration = .makeClientConfiguration(),
        logger: Logger? = nil,
        metrics: ModbusMetrics? = nil,
    ) {
        configuration = ModbusClientConfiguration(
            host: host,
            port: port,
            timeout: timeout,
        )
        self.tlsConfiguration = tlsConfiguration
        self.logger = logger
        self.metrics = metrics
        transactionIdGenerator = TransactionIdGenerator()
        _state = Mutex(.disconnected)
        _channel = Mutex(nil)
        _lastActivity = Mutex(ContinuousClock.now)
        _idleTimerTask = Mutex(nil)
        _currentReconnectDelay = Mutex(nil)
        eventLoopGroup = MultiThreadedEventLoopGroup.singleton
    }

    /// Creates a Modbus TLS client with configuration.
    ///
    /// - Parameters:
    ///   - configuration: Client configuration (port defaults to 802 if not specified)
    ///   - tlsConfiguration: TLS settings
    ///   - logger: Optional logger for debugging
    ///   - metrics: Optional metrics for observability
    public init(
        configuration: ModbusClientConfiguration,
        tlsConfiguration: ModbusTLSConfiguration = .makeClientConfiguration(),
        logger: Logger? = nil,
        metrics: ModbusMetrics? = nil,
    ) {
        self.configuration = configuration
        self.tlsConfiguration = tlsConfiguration
        self.logger = logger
        self.metrics = metrics
        transactionIdGenerator = TransactionIdGenerator()
        _state = Mutex(.disconnected)
        _channel = Mutex(nil)
        _lastActivity = Mutex(ContinuousClock.now)
        _idleTimerTask = Mutex(nil)
        _currentReconnectDelay = Mutex(nil)
        eventLoopGroup = MultiThreadedEventLoopGroup.singleton
    }

    deinit {
        _idleTimerTask.withLock { $0?.cancel() }
    }

    // MARK: Public

    /// Client configuration.
    public let configuration: ModbusClientConfiguration

    /// TLS configuration.
    public let tlsConfiguration: ModbusTLSConfiguration

    /// Whether the client is currently connected.
    public var isConnected: Bool {
        _state.withLock { $0 == .connected }
    }

    /// Current connection state.
    public var connectionState: ConnectionState {
        _state.withLock { $0 }
    }

    /// Connects to the Modbus device over TLS.
    ///
    /// Establishes a TLS connection using the configured parameters.
    /// Per Modbus/TCP Security spec, TLS 1.2+ is required.
    ///
    /// - Throws: `ModbusClientError.connectionFailed` if connection fails
    /// - Throws: `ModbusClientError.tlsHandshakeFailed` if TLS negotiation fails
    /// - Throws: `ModbusClientError.timeout` if connection times out
    public func connect() async throws(ModbusClientError) {
        var currentState = _state.withLock { $0 }

        if currentState == .connected {
            return
        }

        // Wait for disconnecting to complete
        if currentState == .disconnecting {
            let startTime = ContinuousClock.now
            while currentState == .disconnecting {
                do {
                    try await Task.sleep(for: .milliseconds(10))
                } catch {
                    throw .connectionFailed("Connection cancelled while waiting for close")
                }
                let elapsed = ContinuousClock.now - startTime
                if elapsed > configuration.timeout {
                    throw .connectionFailed("Timeout waiting for previous connection to close")
                }
                currentState = _state.withLock { $0 }
            }
        }

        guard currentState == .disconnected else {
            if currentState == .connected {
                return
            }
            throw .connectionFailed("Invalid state: \(currentState)")
        }

        // Atomically transition to .connecting
        var transitioned = false
        _state.withLock { state in
            if state == .disconnected {
                state = .connecting
                transitioned = true
            }
        }

        guard transitioned else {
            let finalState = _state.withLock { $0 }
            if finalState == .connected {
                return
            }
            throw .connectionFailed("Failed to transition to connecting state: \(finalState)")
        }

        logger?.debug("Connecting to \(configuration.host):\(configuration.port) (TLS)")

        do {
            // Build NIOSSL configuration
            let nioSSLConfig = tlsConfiguration.makeNIOSSLConfiguration()
            let sslContext: NIOSSLContext
            do {
                sslContext = try NIOSSLContext(configuration: nioSSLConfig)
            } catch {
                _state.withLock { $0 = .disconnected }
                throw ModbusClientError.tlsConfigurationError("\(error)")
            }

            // Convert Duration to NIO TimeAmount
            let timeoutNanos = configuration.timeout.components.seconds * 1_000_000_000 +
                configuration.timeout.components.attoseconds / 1_000_000_000

            // SNI (Server Name Indication) only supports DNS hostnames, not IP addresses.
            // Per TLS spec, pass nil for serverHostname when connecting to IP addresses.
            let sniHostname: String? = configuration.host.isIPAddress ? nil : configuration.host

            let bootstrap = ClientBootstrap(group: eventLoopGroup)
                .channelOption(.socketOption(.so_reuseaddr), value: 1)
                .channelOption(.socketOption(.so_keepalive), value: 1)
                .connectTimeout(.nanoseconds(timeoutNanos))
                .channelInitializer { [pipelining = configuration.pipelining] channel in
                    // TLS handler first (encryption layer)
                    let sslHandler: NIOSSLClientHandler
                    do {
                        sslHandler = try NIOSSLClientHandler(
                            context: sslContext,
                            serverHostname: sniHostname,
                        )
                    } catch {
                        return channel.eventLoop.makeFailedFuture(error)
                    }

                    // North-Zen fork: always match by transaction id; "serial" mode is a FIFO gate in `sendRequest`
                    // (the upstream single-promise serial handler mismatched concurrent callers, see FORK.md).
                    let handlerMode: ModbusResponseHandler.Mode = .pipelining(maxInFlight: pipelining.maxInFlight)

                    // TLS handler first, then the Modbus handlers (same as TCP). syncOperations: on the event loop;
                    // neither `NIOSSLHandler` nor `ByteToMessageHandler` is `Sendable`.
                    do {
                        try channel.pipeline.syncOperations.addHandlers([
                            sslHandler,
                            ByteToMessageHandler(ModbusFrameDecoder()),
                            ModbusResponseHandler(mode: handlerMode),
                        ])
                        return channel.eventLoop.makeSucceededVoidFuture()
                    } catch {
                        return channel.eventLoop.makeFailedFuture(error)
                    }
                }

            let newChannel = try await bootstrap.connect(
                host: configuration.host,
                port: configuration.port,
            ).get()

            _channel.withLock { $0 = newChannel }
            _state.withLock { $0 = .connected }
            // North-Zen fork: notice a connection closed by the peer (or by an error), otherwise the state stays
            // `.connected` forever and `ensureConnected()` never reconnects.
            newChannel.closeFuture.whenComplete { [weak self] _ in self?.channelDidClose(newChannel) }
            recordActivity()
            metrics?.recordConnect()
            logger?.debug("Connected to \(configuration.host):\(configuration.port) (TLS)")

        } catch let error as ModbusClientError {
            _state.withLock { $0 = .disconnected }
            _channel.withLock { $0 = nil }
            throw error
        } catch {
            _state.withLock { $0 = .disconnected }
            _channel.withLock { $0 = nil }

            let errorString = "\(error)"
            if errorString.contains("timed out") || errorString.contains("timeout") {
                throw .timeout
            }
            if errorString.contains("handshake") || errorString.contains("SSL") || errorString.contains("TLS") {
                throw .tlsHandshakeFailed(errorString)
            }
            throw .connectionFailed(errorString)
        }
    }

    /// Closes the connection gracefully.
    public func close() async {
        let currentState = _state.withLock { $0 }
        guard currentState == .connected || currentState == .connecting else {
            return
        }

        _state.withLock { $0 = .disconnecting }
        cancelIdleTimer()
        logger?.debug("Disconnecting from \(configuration.host):\(configuration.port) (TLS)")

        let ch = _channel.withLock { $0 }
        if let ch {
            try? await ch.close()
        }

        _channel.withLock { $0 = nil }
        _state.withLock { $0 = .disconnected }
        metrics?.recordDisconnect()
        logger?.debug("Disconnected from \(configuration.host):\(configuration.port) (TLS)")
    }

    // MARK: - ModbusClient Protocol

    /// Reads holding registers (Function Code 0x03).
    public func readHoldingRegisters(
        address: UInt16,
        count: UInt16,
        unitId: UInt8,
    ) async throws(ModbusClientError) -> ReadRegistersResponse {
        try validateReadParameters(count: count)
        if let message = ModbusLimits.addressRangeViolation(address: address, count: Int(count)) {
            throw .invalidParameter(message)
        }
        return try await sendReadRegistersRequest(
            functionCode: ModbusFunctionCode.readHoldingRegisters,
            address: address,
            count: count,
            unitId: unitId,
        )
    }

    /// Reads input registers (Function Code 0x04).
    public func readInputRegisters(
        address: UInt16,
        count: UInt16,
        unitId: UInt8,
    ) async throws(ModbusClientError) -> ReadRegistersResponse {
        try validateReadParameters(count: count)
        if let message = ModbusLimits.addressRangeViolation(address: address, count: Int(count)) {
            throw .invalidParameter(message)
        }
        return try await sendReadRegistersRequest(
            functionCode: ModbusFunctionCode.readInputRegisters,
            address: address,
            count: count,
            unitId: unitId,
        )
    }

    /// Writes a single register (Function Code 0x06).
    public func writeSingleRegister(
        address: UInt16,
        value: UInt16,
        unitId: UInt8,
    ) async throws(ModbusClientError) -> WriteSingleRegisterResponse {
        try await sendWriteSingleRegisterRequest(
            address: address,
            value: value,
            unitId: unitId,
        )
    }

    /// Writes multiple registers (Function Code 0x10).
    public func writeMultipleRegisters(
        address: UInt16,
        values: [UInt16],
        unitId: UInt8,
    ) async throws(ModbusClientError) -> WriteMultipleRegistersResponse {
        try validateWriteParameters(values: values)
        if let message = ModbusLimits.addressRangeViolation(address: address, count: values.count) {
            throw .invalidParameter(message)
        }
        return try await sendWriteMultipleRegistersRequest(
            address: address,
            values: values,
            unitId: unitId,
        )
    }

    /// Reads coils (Function Code 0x01).
    public func readCoils(
        address: UInt16,
        count: UInt16,
        unitId: UInt8,
    ) async throws(ModbusClientError) -> ReadBitsResponse {
        try validateReadCoilsParameters(count: count)
        if let message = ModbusLimits.addressRangeViolation(address: address, count: Int(count)) {
            throw .invalidParameter(message)
        }
        return try await sendReadBitsRequest(
            functionCode: ModbusFunctionCode.readCoils,
            address: address,
            count: count,
            unitId: unitId,
        )
    }

    /// Reads discrete inputs (Function Code 0x02).
    public func readDiscreteInputs(
        address: UInt16,
        count: UInt16,
        unitId: UInt8,
    ) async throws(ModbusClientError) -> ReadBitsResponse {
        try validateReadCoilsParameters(count: count)
        if let message = ModbusLimits.addressRangeViolation(address: address, count: Int(count)) {
            throw .invalidParameter(message)
        }
        return try await sendReadBitsRequest(
            functionCode: ModbusFunctionCode.readDiscreteInputs,
            address: address,
            count: count,
            unitId: unitId,
        )
    }

    /// Writes a single coil (Function Code 0x05).
    public func writeSingleCoil(
        address: UInt16,
        value: Bool,
        unitId: UInt8,
    ) async throws(ModbusClientError) -> WriteSingleCoilResponse {
        try await sendWriteSingleCoilRequest(
            address: address,
            value: value,
            unitId: unitId,
        )
    }

    /// Writes multiple coils (Function Code 0x0F).
    public func writeMultipleCoils(
        address: UInt16,
        values: [Bool],
        unitId: UInt8,
    ) async throws(ModbusClientError) -> WriteMultipleCoilsResponse {
        try validateWriteCoilsParameters(values: values)
        if let message = ModbusLimits.addressRangeViolation(address: address, count: values.count) {
            throw .invalidParameter(message)
        }
        return try await sendWriteMultipleCoilsRequest(
            address: address,
            values: values,
            unitId: unitId,
        )
    }

    /// Mask write register (Function Code 0x16).
    public func maskWriteRegister(
        address: UInt16,
        andMask: UInt16,
        orMask: UInt16,
        unitId: UInt8,
    ) async throws(ModbusClientError) -> MaskWriteRegisterResponse {
        try await sendMaskWriteRegisterRequest(
            address: address,
            andMask: andMask,
            orMask: orMask,
            unitId: unitId,
        )
    }

    /// Read/write multiple registers (Function Code 0x17).
    public func readWriteMultipleRegisters(
        readAddress: UInt16,
        readCount: UInt16,
        writeAddress: UInt16,
        writeValues: [UInt16],
        unitId: UInt8,
    ) async throws(ModbusClientError) -> ReadWriteMultipleRegistersResponse {
        try validateReadParameters(count: readCount)
        if let message = ModbusLimits.addressRangeViolation(address: readAddress, count: Int(readCount)) {
            throw .invalidParameter(message)
        }
        try validateReadWriteWriteParameters(values: writeValues)
        if let message = ModbusLimits.addressRangeViolation(address: writeAddress, count: writeValues.count) {
            throw .invalidParameter(message)
        }
        return try await sendReadWriteMultipleRegistersRequest(
            readAddress: readAddress,
            readCount: readCount,
            writeAddress: writeAddress,
            writeValues: writeValues,
            unitId: unitId,
        )
    }

    /// Read FIFO queue (Function Code 0x18).
    public func readFIFOQueue(
        address: UInt16,
        unitId: UInt8,
    ) async throws(ModbusClientError) -> ReadFIFOQueueResponse {
        try await sendReadFIFOQueueRequest(address: address, unitId: unitId)
    }

    // MARK: - File Record Operations (FC 0x14, 0x15)

    /// Read file record (Function Code 0x14).
    ///
    /// Reads records from extended memory files.
    ///
    /// - Parameters:
    ///   - records: File records specifying what to read (file number, record number, length)
    ///   - unitId: Unit identifier (1-247)
    /// - Returns: Response containing file record data
    /// - Throws: `ModbusClientError` on failure
    public func readFileRecord(
        records: [FileRecord],
        unitId: UInt8,
    ) async throws(ModbusClientError) -> ReadFileRecordResponse {
        try await sendReadFileRecordRequest(records: records, unitId: unitId)
    }

    /// Write file record (Function Code 0x15).
    ///
    /// Writes records to extended memory files.
    ///
    /// - Parameters:
    ///   - records: File records with data to write
    ///   - unitId: Unit identifier (1-247)
    /// - Returns: Response echoing the written records
    /// - Throws: `ModbusClientError` on failure
    public func writeFileRecord(
        records: [FileRecord],
        unitId: UInt8,
    ) async throws(ModbusClientError) -> WriteFileRecordResponse {
        try await sendWriteFileRecordRequest(records: records, unitId: unitId)
    }

    // MARK: Internal

    // MARK: Internal (ModbusTCPTransport)

    var logger: Logger?
    var metrics: ModbusMetrics?

    var channel: Channel? {
        _channel.withLock { $0 }
    }

    func nextTransactionId() -> UInt16 {
        transactionIdGenerator.next()
    }

    func recordActivity() {
        _lastActivity.withLock { $0 = ContinuousClock.now }
        resetIdleTimer()
    }

    func ensureConnected() async throws(ModbusClientError) {
        let currentState = _state.withLock { $0 }

        if currentState == .connected {
            resetReconnectDelay()
            return
        }

        switch configuration.reconnectionStrategy {
        case .disabled:
            throw .notConnected

        case .immediate:
            metrics?.recordReconnection()
            try await connect()
            resetReconnectDelay()

        case let .exponentialBackoff(initialDelay, maxDelay):
            let delay = _currentReconnectDelay.withLock { currentDelay -> Duration in
                let delayToUse = currentDelay ?? initialDelay
                let nextDelay = min(delayToUse * 2, maxDelay)
                currentDelay = nextDelay
                return delayToUse
            }

            do {
                try await Task.sleep(for: delay)
            } catch {
                throw .connectionFailed("Reconnection cancelled")
            }
            metrics?.recordReconnection()
            try await connect()
        }
    }

    /// Sends a request and waits for the response with the same transaction ID.
    ///
    /// North-Zen fork: serial mode (default) takes a FIFO gate so only one request is on the wire at a time; the
    /// pending entry is registered before the write; every response is matched by transaction ID. Pipelining mode
    /// skips the gate and allows up to `maxInFlight` requests.
    func sendRequest(
        channel: Channel,
        data: ByteBuffer,
        transactionId: UInt16,
    ) async throws(ModbusClientError) -> [UInt8] {
        let handler: ModbusResponseHandler
        do {
            handler = try await channel.pipeline.handler(type: ModbusResponseHandler.self).get()
        } catch {
            throw .ioError("Handler not found: \(error)")
        }

        let eventLoop = channel.eventLoop

        // Choose timeout based on mode
        let timeout = configuration.pipelining.isEnabled
            ? configuration.pipelining.requestTimeout
            : configuration.timeout

        // Serial mode: one request on the wire at a time (FIFO gate). Pipelining mode: up to maxInFlight, matched by id.
        let serial = !configuration.pipelining.isEnabled
        if serial {
            do { try await serialGate.acquire() } catch { throw .ioError("request cancelled while queued") }
        }
        defer { if serial { serialGate.release() } }

        // Register BEFORE write: the response may arrive before the await point.
        let promise = eventLoop.makePromise(of: [UInt8].self)
        do {
            try handler.registerRequest(transactionId: transactionId, promise: promise)
            metrics?.recordPipeliningPendingRequests(handler.pendingCount)
        } catch {
            if case .tooManyPendingRequests = error {
                metrics?.recordPipeliningBackpressure()
            }
            throw error
        }

        do {
            try await channel.writeAndFlush(data)
            recordActivity()
        } catch {
            handler.cancelRequest(transactionId: transactionId)
            metrics?.recordPipeliningPendingRequests(handler.pendingCount)
            throw .ioError("Write failed: \(error)")
        }

        return try await waitForPipeliningResponse(
            promise: promise,
            transactionId: transactionId,
            handler: handler,
            timeout: timeout,
            eventLoop: eventLoop,
        )
    }

    func mapMBAPError(_ error: MBAPError) -> ModbusClientError {
        switch error {
        case let .transactionIdMismatch(expected, got):
            .transactionIdMismatch(expected: expected, got: got)
        case let .unitIdMismatch(expected, got):
            .unitIdMismatch(expected: expected, got: got)
        default:
            .mbapError("\(error)")
        }
    }

    func mapPDUError(_ error: PDUError) -> ModbusClientError {
        switch error {
        case let .exceptionResponse(exception):
            .modbusException(exception)
        default:
            .pduError("\(error)")
        }
    }

    // MARK: Private

    private let eventLoopGroup: EventLoopGroup
    private let serialGate = FIFOGate()
    private let transactionIdGenerator: TransactionIdGenerator
    private let _state: Mutex<ConnectionState>
    private let _channel: Mutex<Channel?>
    private let _lastActivity: Mutex<ContinuousClock.Instant>
    private let _idleTimerTask: Mutex<Task<Void, Never>?>
    private let _currentReconnectDelay: Mutex<Duration?>

    // MARK: - Private Response Waiters

    /// Waits for the response with this Transaction ID.
    ///
    /// North-Zen fork: the timeout is a one-shot task on the channel's event loop (upstream raced two child
    /// tasks per request: a task group plus `Task.sleep`), and task cancellation removes the pending entry.
    private func waitForPipeliningResponse(
        promise: EventLoopPromise<[UInt8]>,
        transactionId: UInt16,
        handler: ModbusResponseHandler,
        timeout: Duration,
        eventLoop: EventLoop,
    ) async throws(ModbusClientError) -> [UInt8] {
        let nanos = timeout.components.seconds * 1_000_000_000 + timeout.components.attoseconds / 1_000_000_000
        let timer = eventLoop.scheduleTask(in: .nanoseconds(nanos)) {
            handler.failRequest(transactionId: transactionId, error: ModbusClientError.timeout)
        }
        defer { timer.cancel() }
        do {
            let result = try await withTaskCancellationHandler {
                try await promise.futureResult.get()
            } onCancel: {
                handler.cancelRequest(transactionId: transactionId)
            }
            metrics?.recordPipeliningPendingRequests(handler.pendingCount)
            return result
        } catch {
            handler.cancelRequest(transactionId: transactionId)
            if let modbusError = error as? ModbusClientError {
                if case .timeout = modbusError { metrics?.recordPipeliningTimeout() }
                metrics?.recordPipeliningPendingRequests(handler.pendingCount)
                throw modbusError
            }
            metrics?.recordPipeliningPendingRequests(handler.pendingCount)
            if error is CancellationError { throw .ioError("request cancelled") }
            throw .ioError("\(error)")
        }
    }

    /// Resets the idle timer.
    /// Reference: goburrow/modbus `time.AfterFunc(mb.IdleTimeout, mb.closeIdle)`
    private func resetIdleTimer() {
        guard let idleTimeout = configuration.idleTimeout else {
            return
        }

        _idleTimerTask.withLock { task in
            task?.cancel()
            task = Task { [weak self] in
                try? await Task.sleep(for: idleTimeout)
                guard !Task.isCancelled else {
                    return
                }
                await self?.closeIfIdle()
            }
        }
    }

    /// Called when `channel` closed. Only acts if it is still the current channel and nobody is closing on purpose.
    private func channelDidClose(_ channel: Channel) {
        let isCurrent = _channel.withLock { current -> Bool in
            guard let current, current === channel else { return false }
            return true
        }
        guard isCurrent else { return }
        let transitioned = _state.withLock { state -> Bool in
            guard state == .connected else { return false }
            state = .disconnected
            return true
        }
        guard transitioned else { return }
        _channel.withLock { if $0 === channel { $0 = nil } }
        cancelIdleTimer()
        metrics?.recordDisconnect()
        logger?.debug("Connection closed by peer: \(configuration.host):\(configuration.port)")
    }

    private func cancelIdleTimer() {
        _idleTimerTask.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    private func closeIfIdle() async {
        guard let idleTimeout = configuration.idleTimeout else {
            return
        }

        let lastActivity = _lastActivity.withLock { $0 }
        let elapsed = ContinuousClock.now - lastActivity

        if elapsed >= idleTimeout {
            await close()
        }
    }

    private func resetReconnectDelay() {
        _currentReconnectDelay.withLock { $0 = nil }
    }
}

// MARK: - Scoped Client Helper

/// Executes a closure with a connected Modbus TLS client, ensuring proper cleanup.
///
/// This function follows the scoped resource management pattern.
/// The client is automatically closed when the closure exits.
///
/// ## Example
///
/// ```swift
/// let registers = try await withModbusTLSClient(host: "192.168.1.100") { client in
///     try await client.readHoldingRegisters(address: 0, count: 10, unitId: 1).registers
/// }
/// ```
///
/// - Parameters:
///   - host: Hostname or IP address
///   - port: TLS port (default: 802)
///   - timeout: Connection and read timeout (default: 3 seconds)
///   - tlsConfiguration: TLS settings (default: secure client config)
///   - logger: Optional logger for debugging
///   - metrics: Optional metrics for observability
///   - body: Closure that receives the connected client
/// - Returns: The result of the closure
/// - Throws: Connection errors or errors from the closure
@inlinable
public func withModbusTLSClient<Result>(
    host: String,
    port: Int = ModbusTLSDefaultPort,
    timeout: Duration = .seconds(3),
    tlsConfiguration: ModbusTLSConfiguration = .makeClientConfiguration(),
    logger: Logger? = nil,
    metrics: ModbusMetrics? = nil,
    _ body: (ModbusTLSClient) async throws -> Result,
) async throws -> Result {
    let client = ModbusTLSClient(
        host: host,
        port: port,
        timeout: timeout,
        tlsConfiguration: tlsConfiguration,
        logger: logger,
        metrics: metrics,
    )
    try await client.connect()

    do {
        let result = try await body(client)
        await client.close()
        return result
    } catch {
        await client.close()
        throw error
    }
}

#endif // TLS
