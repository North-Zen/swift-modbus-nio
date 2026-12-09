// SPDX-License-Identifier: Apache-2.0
// Copyright 2025 North-Zen contributors (fork modification; original project copyright Petro Rovenskyi)

import NIOCore
import NIOPosix
#if TLS
import NIOSSL
#endif
@testable import ModbusKit

/// A scriptable in-process Modbus/TCP slave on 127.0.0.1 for integration tests of the TCP client.
final class TestSlave: @unchecked Sendable {
    enum Action: Sendable {
        /// Send `bytes` after `after`, optionally split into `chunk`-byte writes (1 ms apart).
        case reply([UInt8], after: Duration = .zero, chunk: Int? = nil)
        case ignore
        case close
    }

    let port: Int
    private let channel: Channel
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    /// `respond(index, frame)`: `index` counts requests on the connection from 1; `frame` is a full MBAP frame.
    #if TLS
    typealias SSLContext = NIOSSLContext
    #else
    typealias SSLContext = Never
    #endif

    /// With `sslContext` the slave speaks Modbus/TLS (TLS trait only).
    init(sslContext: SSLContext? = nil, respond: @escaping @Sendable (Int, [UInt8]) -> Action) async throws {
        channel = try await ServerBootstrap(group: group)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in
                do {
                    #if TLS
                    if let sslContext { try ch.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: sslContext)) }
                    #endif
                    try ch.pipeline.syncOperations.addHandlers([ByteToMessageHandler(ModbusFrameDecoder()), SlaveHandler(respond: respond)])
                    return ch.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return ch.eventLoop.makeFailedFuture(error)
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        port = channel.localAddress?.port ?? 0
    }

    func shutdown() async {
        try? await channel.close()
        try? await group.shutdownGracefully()
    }

    /// FC03: register i holds `address + i`; addresses >= 1000 answer exception 0x02. FC06 echoes the request.
    static func standard(_ f: [UInt8]) -> [UInt8] {
        guard f.count >= 12 else { return f }
        let fc = f[7], address = Int(f[8]) << 8 | Int(f[9])
        if address >= 1000 { return Array(f[0..<4]) + [0, 3, f[6], fc | 0x80, 0x02] }
        if fc == 0x03 {
            let qty = Int(f[10]) << 8 | Int(f[11])
            var body: [UInt8] = []
            for i in 0..<qty { let v = UInt16(truncatingIfNeeded: address + i); body += [UInt8(v >> 8), UInt8(v & 0xFF)] }
            let len = 3 + body.count
            return Array(f[0..<4]) + [UInt8(len >> 8), UInt8(len & 0xFF), f[6], fc, UInt8(body.count)] + body
        }
        return f
    }

    private final class SlaveHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = [UInt8]
        let respond: @Sendable (Int, [UInt8]) -> Action
        var count = 0
        init(respond: @escaping @Sendable (Int, [UInt8]) -> Action) { self.respond = respond }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let frame = unwrapInboundIn(data)
            count += 1
            let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
            switch respond(count, frame) {
            case .ignore: break
            case .close: context.close(promise: nil)
            case let .reply(bytes, after, chunk):
                let pieces: [[UInt8]] = chunk.map { n in stride(from: 0, to: bytes.count, by: n).map { Array(bytes[$0..<min($0 + n, bytes.count)]) } } ?? [bytes]
                for (i, piece) in pieces.enumerated() {
                    let delay = after + .milliseconds(chunk == nil ? 0 : i)
                    let ns = delay.components.seconds * 1_000_000_000 + delay.components.attoseconds / 1_000_000_000
                    context.eventLoop.scheduleTask(in: .nanoseconds(ns)) {
                        let ctx = bound.value
                        var buf = ctx.channel.allocator.buffer(capacity: piece.count)
                        buf.writeBytes(piece)
                        ctx.writeAndFlush(NIOAny(buf), promise: nil)
                    }
                }
            }
        }
    }
}
