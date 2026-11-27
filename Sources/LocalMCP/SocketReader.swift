import Foundation
import Synchronization

// Reading a client's socket, for both servers. Each connection gets its own thread doing plain
// blocking reads. Not `FileHandle.bytes`: every AsyncBytes iterator refills with a blocking read
// on one shared serial queue, so a single idle client (Claude Desktop keeps its chat's connection
// open) stalls every other connection until it sends something: a second client's ping waited 5 s.

/// Buffered blocking reads from a socket.
final class SocketReader: @unchecked Sendable {
    /// A line longer than this ends the connection rather than growing without bound.
    static let maximumLineBytes = 4_000_000

    private let fd: Int32
    private var buffer = [UInt8](repeating: 0, count: 65_536)
    private var start = 0
    private var end = 0

    init(_ fd: Int32) {
        self.fd = fd
    }

    /// The next byte, or `nil` once the other end closes or the read fails.
    func nextByte() -> UInt8? {
        if start == end {
            var count: Int
            repeat {
                count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            } while count < 0 && errno == EINTR
            guard count > 0 else { return nil }
            start = 0
            end = count
        }
        defer { start += 1 }
        return buffer[start]
    }

    /// The next line without its line ending (LF, or CR LF), or `nil` at the end.
    func nextLine() -> String? {
        var line: [UInt8] = []
        while let byte = nextByte() {
            if byte == 10 {
                if line.last == 13 { line.removeLast() }
                return String(decoding: line, as: UTF8.self)
            }
            line.append(byte)
            guard line.count <= Self.maximumLineBytes else { return nil }
        }
        return line.isEmpty ? nil : String(decoding: line, as: UTF8.self)
    }
}

/// Runs `work` and blocks the calling thread until it finishes. For a connection's own thread
/// to wait on the main actor, where the session answers; never call it on the main thread.
func waitFor<Result: Sendable>(_ work: @escaping @Sendable () async -> Result) -> Result {
    let box = WaitBox<Result>()
    let done = DispatchSemaphore(value: 0)
    Task {
        let result = await work()
        box.value.withLock { $0 = result }
        done.signal()
    }
    done.wait()
    // The task always stores a result before signaling.
    return box.value.withLock { $0! }
}

/// Carries `waitFor`'s result from its task back to the waiting thread.
private final class WaitBox<Result: Sendable>: Sendable {
    let value = Mutex<Result?>(nil)
}
