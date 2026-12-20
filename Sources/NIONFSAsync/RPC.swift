import Foundation
import NIOCore
import NIOPosix

/// TCP record framing from RFC 5531. There is at most one outstanding call
/// per connection. A failed call invalidates the stream; writes are never replayed.
final class NFSRPC: Sendable {
    private let channel: any Channel
    private let replies: RPCReplies
    let uid: UInt32
    let gid: UInt32
    var isConnected: Bool { channel.isActive }

    private init(_ channel: any Channel, replies: RPCReplies, uid: UInt32, gid: UInt32) {
        self.channel = channel
        self.replies = replies
        self.uid = uid
        self.gid = gid
    }

    static func open(host: String, port: Int, uid: UInt32, gid: UInt32) async throws -> NFSRPC {
        guard (1...65535).contains(port), !host.isEmpty, host.utf8.count <= 255,
              !host.utf8.contains(where: { $0 <= 32 || $0 == 127 || "/\\@?#".utf8.contains($0) })
        else { throw NFSClientError.invalidAddress }
        try Task.checkCancellation()
        let replies = RPCReplies()
        do {
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(.seconds(10))

                .connect(host: host, port: port).get()
            do {
                // Install the single-flight handler on the winning socket only.
                // Concurrent IPv4/IPv6 connection attempts cannot share reply state.
                try await channel.pipeline.addHandler(replies).get()
                try Task.checkCancellation()
                guard channel.isActive else { throw NFSClientError.disconnected }
            } catch {
                channel.close(promise: nil)
                throw error
            }
            return NFSRPC(channel, replies: replies, uid: uid, gid: gid)
        } catch {
            try Task.checkCancellation()
            if case ChannelError.connectTimeout = error { throw NFSClientError.timeout }
            throw NFSClientError.disconnected
        }
    }

    func whenDisconnected(_ handler: @escaping @Sendable () -> Void) {
        channel.closeFuture.whenComplete { _ in handler() }
    }

    deinit { close() }
    func close() { channel.close(promise: nil) }

    func call(program: UInt32 = 100003, version: UInt32, procedure: UInt32, body: XDR) async throws -> XDR {
        try Task.checkCancellation()
        let id = UInt32.random(in: 0 ... .max)
        var credential = XDR()
        credential.u32(id)
        credential.string("nfs-client")
        credential.u32(uid)
        credential.u32(gid)
        credential.u32(0)
        var payload = XDR()
        payload.u32(id)
        payload.u32(0)
        payload.u32(2)
        payload.u32(program)
        payload.u32(version)
        payload.u32(procedure)
        payload.u32(1) // AUTH_SYS
        payload.opaque(credential.data)
        payload.u32(0) // AUTH_NONE verifier
        payload.u32(0)
        payload.fixed(body.data)
        let message = payload.data
        let promise = channel.eventLoop.makePromise(of: Data.self)
        let data = try await withTaskCancellationHandler {
            channel.eventLoop.execute { [self] in
                replies.issue(message, channel: channel, promise: promise)
            }
            return try await promise.futureResult.get()
        } onCancel: {
            self.close()
        }
        var reply = XDR(data)
        guard try reply.u32() == id, try reply.u32() == 1 else { close(); throw NFSClientError.invalidResponse }
        guard try reply.u32() == 0 else {
            throw try reply.u32() == 1 ? NFSClientError.accessDenied : .unsupportedVersion
        }
        _ = try reply.u32()
        _ = try reply.opaque(max: 400)
        switch try reply.u32() {
        case 0: return reply
        case 1,2,3: throw NFSClientError.unsupportedVersion
        default: throw NFSClientError.invalidResponse
        }
    }
}

/// All state is confined to the channel's event loop.
private final class RPCReplies: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private var pending: EventLoopPromise<Data>?
    private var timer: Scheduled<Void>?
    private var buffer = ByteBuffer()
    private var record = Data()
    private var fragments = 0
    private static let limit = 8 << 20

    func issue(_ payload: Data, channel: any Channel, promise: EventLoopPromise<Data>) {
        channel.eventLoop.preconditionInEventLoop()
        guard pending == nil, channel.isActive else { promise.fail(NFSClientError.disconnected); return }
        pending = promise
        timer = channel.eventLoop.scheduleTask(in: .seconds(30)) { [self] in
            finish(.failure(NFSClientError.timeout))
            channel.close(promise: nil)
        }
        var frame = channel.allocator.buffer(capacity: payload.count + 4)
        frame.writeInteger(UInt32(payload.count) | 0x8000_0000)
        frame.writeBytes(payload)
        channel.writeAndFlush(frame).whenFailure { [self] _ in
            finish(.failure(NFSClientError.disconnected))
            channel.close(promise: nil)
        }
    }

    private func finish(_ result: Result<Data, Error>) {
        timer?.cancel()
        timer = nil
        let promise = pending
        pending = nil
        record = Data()
        fragments = 0
        promise?.completeWith(result)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        while let marker = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self) {
            let size = Int(marker & 0x7fff_ffff)
            guard pending != nil, size <= Self.limit - record.count, fragments < 4096 else {
                finish(.failure(NFSClientError.invalidResponse))
                context.close(promise: nil)
                return
            }
            guard buffer.readableBytes >= size + 4 else { break }
            buffer.moveReaderIndex(forwardBy: 4)
            record.append(contentsOf: buffer.readableBytesView.prefix(size))
            buffer.moveReaderIndex(forwardBy: size)
            fragments += 1
            if marker & 0x8000_0000 != 0 { finish(.success(record)) }
        }
        if buffer.readableBytes == 0 { buffer.clear() }
        else if buffer.readerIndex > 65536 { buffer.discardReadBytes() }
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(.failure(NFSClientError.disconnected))
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(.failure(NFSClientError.disconnected))
        context.close(promise: nil)
    }
}
