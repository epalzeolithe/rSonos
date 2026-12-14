import Darwin
import Foundation

/// Maître d'horloge PTP (IEEE 1588 / gPTP, unicast, UDP 319 et 320), partagé par tous les émetteurs : les ports ne
/// s'ouvrent qu'une fois. Les enceintes AirPlay 2 en mode « buffered » se calent sur cette horloge (identifiant `clockID`).
nonisolated final class PTPClock {
    struct Failure: LocalizedError { let errorDescription: String? }

    static let shared = PTPClock()
    private static let base = (wall: Date().timeIntervalSince1970, mono: DispatchTime.now().uptimeNanoseconds)
    /// Secondes sur l'horloge PTP : l'heure au démarrage + le temps monotone écoulé, à l'abri des corrections de l'horloge système.
    static var now: Double { base.wall + Double(DispatchTime.now().uptimeNanoseconds - base.mono) / 1e9 }

    /// Identité de l'horloge, annoncée aux enceintes (SETUP) et dans les messages PTP.
    let clockID = UInt64.random(in: 1...(1 << 62))
    private let queue = DispatchQueue(label: "airplay2.ptp", qos: .userInteractive)
    private var event: Int32 = -1, general: Int32 = -1
    private var sources: [DispatchSourceRead] = []
    private var timer: DispatchSourceTimer?
    private var peers: [String: (addr: sockaddr_in, requests: Int, uses: Int)] = [:]
    private var seqSync: UInt16 = 0, seqAnnounce: UInt16 = 0, tick = 0

    func add(peer ip: String) throws {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        guard inet_pton(AF_INET, ip, &a.sin_addr) == 1 else { throw Failure(errorDescription: "adresse invalide \(ip)") }
        try queue.sync {
            if peers.isEmpty { try open() }
            // Une enceinte peut être suivie à la fois par son groupe (en veille) et par une session en cours.
            if peers[ip] != nil { peers[ip]!.uses += 1 } else { peers[ip] = (a, 0, 1) }
        }
    }

    func remove(peer ip: String) {
        queue.sync {
            guard peers[ip] != nil else { return }
            peers[ip]!.uses -= 1
            if peers[ip]!.uses <= 0 { peers[ip] = nil }
            if peers.isEmpty { close() }
        }
    }

    /// Nombre de `Delay_Req` reçus de l'enceinte : tant qu'il est faible, elle n'est pas encore calée sur notre horloge.
    func requests(from ip: String) -> Int { queue.sync { peers[ip]?.requests ?? 0 } }

    // MARK: Sockets

    private func open() throws {
        event = try Self.bind(319)
        do { general = try Self.bind(320) } catch { Darwin.close(event); event = -1; throw error }
        for fd in [event, general] {
            let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            s.setEventHandler { [weak self] in self?.read(fd) }
            s.resume()
            sources.append(s)
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(31))
        t.setEventHandler { [weak self] in self?.step() }
        t.resume()
        timer = t
    }

    private func close() {
        timer?.cancel(); timer = nil
        sources.forEach { $0.cancel() }; sources.removeAll()
        if event >= 0 { Darwin.close(event); event = -1 }
        if general >= 0 { Darwin.close(general); general = -1 }
    }

    private static func bind(_ port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw Failure(errorDescription: "horloge PTP : socket impossible") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var s = sockaddr_in()
        s.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); s.sin_family = sa_family_t(AF_INET)
        s.sin_port = port.bigEndian; s.sin_addr.s_addr = INADDR_ANY
        let ok = withUnsafePointer(to: &s) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0 else {
            let e = errno
            Darwin.close(fd)
            throw Failure(errorDescription: "horloge PTP : port \(port) indisponible (\(String(cString: strerror(e))))")
        }
        return fd
    }

    private func send(_ d: Data, via fd: Int32, to ip: sockaddr_in, port: UInt16) {
        var dest = ip
        dest.sin_port = port.bigEndian
        d.withUnsafeBytes { raw in
            withUnsafePointer(to: &dest) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
    }

    // MARK: Messages (profil gPTP : transportSpecific 1, mêmes drapeaux et TLV que les enceintes)

    private var idBytes: [UInt8] { withUnsafeBytes(of: clockID.bigEndian) { Array($0) } }

    private func header(_ type: UInt8, length: Int, seq: UInt16, control: UInt8, interval: Int8) -> Data {
        var d = Data([0x10 | (type & 0x0F), 2, UInt8(length >> 8), UInt8(length & 255), 0, 0, 0x06, 0x00])
        d.append(Data(count: 12))              // correction + réservé
        d.append(contentsOf: idBytes)
        d.append(contentsOf: [0, 1])           // numéro de port
        d.append(UInt8(seq >> 8)); d.append(UInt8(seq & 255))
        d.append(control); d.append(UInt8(bitPattern: interval))
        return d
    }

    private func timestamp(_ t: Double) -> Data {
        let s = UInt64(t), ns = UInt32((t - floor(t)) * 1e9)
        var d = Data()
        for i in (0..<6).reversed() { d.append(UInt8((s >> (8 * UInt64(i))) & 255)) }
        for i in (0..<4).reversed() { d.append(UInt8((ns >> (8 * UInt32(i))) & 255)) }
        return d
    }

    /// Toutes les 31 ms : Sync + Follow_Up ; chaque quart de seconde : Announce. Les enceintes se calent ainsi en
    /// environ une seconde au lieu de deux à cinq (rythme standard gPTP). Priorité 100, (priorité 100, meilleure que les 248 des enceintes).
    private func step() {
        if tick % 8 == 0 {
            var m = header(0x0B, length: 76, seq: seqAnnounce, control: 5, interval: -2)
            seqAnnounce &+= 1
            m.append(timestamp(0))
            m.append(contentsOf: [0, 0, 0])               // décalage UTC + réservé
            m.append(100)                                 // priorité 1
            m.append(contentsOf: [248, 0xFE, 0xFF, 0xFF]) // classe, précision, variance
            m.append(128)                                 // priorité 2
            m.append(contentsOf: idBytes)                 // maître
            m.append(contentsOf: [0, 0, 0xA0])            // pas retirés, oscillateur interne
            m.append(contentsOf: [0, 8, 0, 8])            // TLV « chemin »
            m.append(contentsOf: idBytes)
            for p in peers.values { send(m, via: general, to: p.addr, port: 320) }
        }
        tick += 1
        var sync = header(0x00, length: 44, seq: seqSync, control: 0, interval: -5)
        sync.append(timestamp(0))
        var follow = header(0x08, length: 76, seq: seqSync, control: 2, interval: -5)
        follow.append(timestamp(Self.now))
        follow.append(contentsOf: [0, 3, 0, 0x1C, 0, 0x80, 0xC2, 0, 0, 1])  // TLV « informations de suivi » 802.1AS
        follow.append(Data(count: 4)); follow.append(contentsOf: [0, 1]); follow.append(Data(count: 16))
        seqSync &+= 1
        for p in peers.values {
            send(sync, via: event, to: p.addr, port: 319)
            send(follow, via: general, to: p.addr, port: 320)
        }
    }

    private func read(_ fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 512)
        while true {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, MSG_DONTWAIT, $0, &len) } }
            if n <= 0 { return }
            let received = Self.now
            guard buf[0] & 0x0F == 1, n >= 44 else { continue } // seuls les Delay_Req nous intéressent
            peers[String(cString: inet_ntoa(from.sin_addr))]?.requests += 1
            var r = header(0x09, length: 54, seq: UInt16(buf[30]) << 8 | UInt16(buf[31]), control: 3, interval: 0x7F)
            r.append(timestamp(received))
            r.append(contentsOf: buf[20..<30])  // identité du demandeur
            send(r, via: general, to: from, port: 320)
        }
    }
}
