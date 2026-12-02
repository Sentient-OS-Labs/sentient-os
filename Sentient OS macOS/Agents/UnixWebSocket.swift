// A minimal WebSocket client over a Unix domain socket, which is how Codex's local app-server
// daemon listens. Text messages only: `open`, `send`, the `messages` stream, `close`.
// URLSession and Network.framework's WebSocket support need a host and port, so the handshake
// and framing (RFC 6455, client side) are done here over a plain POSIX socket.

import Foundation
import Darwin
import os

nonisolated final class UnixWebSocket: @unchecked Sendable {
    enum Failure: Error { case pathTooLong, connect(Int32), handshake, closed, oversized }

    let messages: AsyncThrowingStream<Data, Error>
    private let descriptor: Int32
    /// Held for a whole frame write, and by the reader while it releases the descriptor, so a
    /// writer never touches a descriptor number that has been handed back to the system.
    private let writing = NSLock()
    private struct Lifecycle { var closed = false; var released = false }
    private let lifecycle = OSAllocatedUnfairLock(initialState: Lifecycle())
    private static let maximumMessage = 32 * 1_024 * 1_024

    /// Connects and completes the upgrade before returning. Blocking; call off the main actor.
    static func open(path: String, resource: String = "/rpc") throws -> UnixWebSocket {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { throw Failure.pathTooLong }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
        }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Failure.connect(errno) }
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var sendLimit = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &sendLimit, socklen_t(MemoryLayout<timeval>.size))
        let status = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard status == 0 else { let code = errno; Darwin.close(descriptor); throw Failure.connect(code) }
        do {
            let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            let request = "GET \(resource) HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
                + "Connection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n"
            try write(descriptor, Data(request.utf8))
            var head = Data()
            while head.range(of: Data("\r\n\r\n".utf8)) == nil {
                guard head.count < 16_384 else { throw Failure.handshake }
                head.append(try read(descriptor, 1))
            }
            let firstLine = String(decoding: head.prefix(while: { $0 != 13 }), as: UTF8.self)
            guard firstLine.split(separator: " ").dropFirst().first == "101" else { throw Failure.handshake }
        } catch { Darwin.close(descriptor); throw error }
        limit = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        return UnixWebSocket(descriptor: descriptor)
    }

    private init(descriptor: Int32) {
        self.descriptor = descriptor
        var feed: AsyncThrowingStream<Data, Error>.Continuation!
        messages = AsyncThrowingStream { feed = $0 }
        let continuation = feed!
        Thread.detachNewThread { [self] in
            do {
                var assembled = Data()
                while true {
                    let header = try Self.read(descriptor, 2)
                    let final = header[0] & 0x80 != 0, opcode = header[0] & 0x0F
                    var length = Int(header[1] & 0x7F)
                    if length == 126 {
                        length = try Self.read(descriptor, 2).reduce(0) { $0 << 8 | Int($1) }
                    } else if length == 127 {
                        let wide = try Self.read(descriptor, 8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                        guard wide <= UInt64(Self.maximumMessage) else { throw Failure.oversized }
                        length = Int(wide)
                    }
                    guard assembled.count + length <= Self.maximumMessage else { throw Failure.oversized }
                    let payload = length == 0 ? Data() : try Self.read(descriptor, length)
                    switch opcode {
                    case 0x8: throw Failure.closed
                    case 0x9: try frame(0xA, payload)
                    case 0xA: break
                    default:
                        assembled.append(payload)
                        if final { continuation.yield(assembled); assembled = Data() }
                    }
                }
            } catch {
                // Only this thread reads, and only this thread releases the descriptor: the number
                // cannot be reused by another file while a read on it is still possible.
                writing.lock()
                lifecycle.withLock { $0.closed = true; $0.released = true }
                Darwin.close(descriptor)
                writing.unlock()
                continuation.finish(throwing: error)
            }
        }
    }

    func send(_ text: Data) throws { try frame(0x1, text) }

    /// Ends both directions. That wakes the reader, which then releases the descriptor, and
    /// fails a write that is stuck, so this never waits behind one.
    func close() {
        lifecycle.withLock { state in
            guard !state.closed else { return }
            state.closed = true
            if !state.released { shutdown(descriptor, SHUT_RDWR) }
        }
    }

    /// Client frames are always masked.
    private func frame(_ opcode: UInt8, _ payload: Data) throws {
        var data = Data([0x80 | opcode])
        if payload.count < 126 {
            data.append(0x80 | UInt8(payload.count))
        } else if payload.count < 65_536 {
            data.append(0x80 | 126)
            data.append(contentsOf: [UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        } else {
            data.append(0x80 | 127)
            data.append(contentsOf: (0..<8).reversed().map { UInt8((UInt64(payload.count) >> (UInt64($0) * 8)) & 0xFF) })
        }
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        data.append(contentsOf: mask)
        data.append(contentsOf: payload.enumerated().map { $1 ^ mask[$0 % 4] })
        writing.lock(); defer { writing.unlock() }
        guard !lifecycle.withLock({ $0.closed }) else { throw Failure.closed }
        try Self.write(descriptor, data)
    }

    private static func write(_ descriptor: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let count = Darwin.write(descriptor, buffer.baseAddress! + sent, buffer.count - sent)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Failure.closed }
                sent += count
            }
        }
    }

    private static func read(_ descriptor: Int32, _ count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            var received = 0
            while received < count {
                let got = Darwin.read(descriptor, buffer.baseAddress! + received, count - received)
                if got < 0, errno == EINTR { continue }
                guard got > 0 else { throw Failure.closed }
                received += got
            }
        }
        return data
    }
}
