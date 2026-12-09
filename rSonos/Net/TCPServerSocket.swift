import Darwin
import Foundation

// MARK: - Socket TCP d'écoute

/// Écoute TCP double pile sur un port libre choisi par le système (connu immédiatement, contrairement à NWListener).
nonisolated final class TCPServerSocket {
    private let fd: Int32
    private let queue: DispatchQueue
    private var source: DispatchSourceRead?
    private var clients: [Int32: DispatchSourceRead] = [:]
    private(set) var port: UInt16 = 0
    var onData: ((Data) -> Void)?
    var onConnect: (() -> Void)?

    init?(queue: DispatchQueue) {
        self.queue = queue
        fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var off: Int32 = 0, on: Int32 = 1
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_addr = in6addr_any
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        guard ok == 0, listen(fd, 4) == 0 else { Darwin.close(fd); return nil }
        var bound = sockaddr_in6()
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: bound.sin6_port)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptAll() }
        let descriptor = fd
        src.setCancelHandler { Darwin.close(descriptor) }
        source = src
        src.resume()
    }

    private func acceptAll() {
        while true {
            let c = accept(fd, nil, nil)
            guard c >= 0 else { return }
            var on: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var big: Int32 = 1 << 20
            setsockopt(c, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(c, F_SETFL, O_NONBLOCK)
            let src = DispatchSource.makeReadSource(fileDescriptor: c, queue: queue)
            src.setEventHandler { [weak self] in self?.read(c) }
            src.setCancelHandler { Darwin.close(c) }
            clients[c] = src
            src.resume()
            onConnect?()
        }
    }

    private func read(_ c: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(c, &buf, buf.count)
            if n > 0 { onData?(Data(buf[0..<n])); continue }
            if n == 0 || errno != EAGAIN { clients.removeValue(forKey: c)?.cancel() }
            return
        }
    }

    func close() {
        onData = nil; onConnect = nil
        for s in clients.values { s.cancel() }
        clients.removeAll()
        source?.cancel(); source = nil
    }
}
