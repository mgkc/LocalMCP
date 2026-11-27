import Foundation
import Synchronization

/// A running server for one transport: a Unix socket (`MCPSocketServer`) or localhost HTTP (`MCPHTTPServer`).
public protocol MCPListener: Sendable {
    /// Stops listening and hangs up on everyone connected. Safe to call more than once.
    func stop()
}

/// Listens on a Unix socket for assistants and gives each connection's lines to `session`.
/// Only this user can connect: the socket is theirs alone (mode 0600). The last app to start
/// takes the path; stopping removes it only if it's still this one's.
public final class MCPSocketServer: MCPListener {
    public struct Failure: LocalizedError {
        public var errorDescription: String?
    }

    public let path: String
    private let listener: Int32
    private let inode: UInt64
    /// The connections open, to hang up on when it stops.
    private final class Clients: Sendable {
        let open = Mutex<Set<Int32>>([])
    }

    private let clients = Clients()
    private let stopped = Mutex(false)

    /// Starts listening at `path`, replacing whatever socket is there.
    public init(path: String, session: MCPSession) throws {
        self.path = path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw Failure(errorDescription: "The socket's path is too long: \(path)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw Failure(errorDescription: "No socket: \(String(cString: strerror(errno)))") }
        unlink(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(listener, 4) == 0 else {
            let reason = String(cString: strerror(errno))
            close(listener)
            throw Failure(errorDescription: "Couldn't listen at \(path): \(reason)")
        }
        var info = stat()
        stat(path, &info)
        self.listener = listener
        inode = UInt64(info.st_ino)

        let clients = self.clients
        let thread = Thread {
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    return
                }
                // A client gone mid-reply must not kill the app with SIGPIPE.
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                clients.open.withLock { _ = $0.insert(client) }
                // Its own thread: an idle client mustn't hold up the others (`SocketReader` explains).
                let connection = Thread {
                    Self.serve(client, session: session)
                    clients.open.withLock { _ = $0.remove(client) }
                    close(client)
                }
                connection.name = "MCP client"
                connection.start()
            }
        }
        thread.name = "MCP listener"
        thread.start()
    }

    /// Stops listening and hangs up on everyone connected. Once: closing a descriptor twice can
    /// close a file opened meanwhile with its number (it failed another test's read).
    public func stop() {
        guard stopped.withLock({ was in defer { was = true }; return !was }) else { return }
        shutdown(listener, SHUT_RDWR)
        close(listener)
        clients.open.withLock { $0.forEach { shutdown($0, SHUT_RDWR) } }
        var info = stat()
        if stat(path, &info) == 0, UInt64(info.st_ino) == inode { unlink(path) }
    }

    /// Answers one client's lines, on that client's thread, until it hangs up.
    private static func serve(_ client: Int32, session: MCPSession) {
        let reader = SocketReader(client)
        while let line = reader.nextLine() {
            guard !line.isEmpty else { continue }
            guard let reply = waitFor({ await session.handle(line) }) else { continue }
            guard write(Array((reply + "\n").utf8), to: client) else { return }
        }
    }

    /// Writes all of `bytes`, or returns false if the client has gone (`MCPHTTPServer` too).
    static func write(_ bytes: [UInt8], to client: Int32) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { Darwin.write(client, $0.baseAddress! + sent, bytes.count - sent) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return false }
            sent += n
        }
        return true
    }
}
