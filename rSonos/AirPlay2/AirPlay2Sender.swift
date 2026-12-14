import CryptoKit
import Darwin
import Foundation

/// Émetteur AirPlay 2 « buffered » (mode R3) : appairage transitoire, canal RTSP chiffré, horloge PTP dont nous sommes le maître,
/// flux type 103 (ALAC non compressé, chiffré ChaCha20-Poly1305, envoyé sur TCP) cadencé par une ancre RTP ↔ horloge PTP.
/// C'est le mode qu'utilise l'iPhone ; le mode « temps réel » (type 96) n'est plus joué par les Sonos.
nonisolated final class AirPlay2Sender {
    struct Failure: LocalizedError { let errorDescription: String? }

    static let sampleRate = 44100.0
    static let framesPerPacket = 352

    private let host: String
    private let port: UInt16
    /// Délai entre l'envoi d'un échantillon et sa restitution par l'enceinte (marge de lecture, comme l'iPhone).
    let latency: Double
    var log: ((String) -> Void)?
    /// La session avec l'enceinte est tombée (hors arrêt demandé).
    var onLost: (() -> Void)?
    /// Valeurs demandées avant la fin de la connexion, appliquées ensuite (file `rtsp`).
    private var wantedVolume: Float?
    private var wantedInfo: (title: String?, artist: String?, album: String?)?
    private var wantedArtwork: Data?
    private var established = false

    /// Audio et ancres.
    private let queue = DispatchQueue(label: "airplay2.sender", qos: .userInteractive)
    /// Requêtes RTSP (bloquantes) : séparées pour ne pas retarder l'audio.
    private let rtsp = DispatchQueue(label: "airplay2.sender.rtsp")

    // Côté `rtsp`
    private var fd: Int32 = -1
    private var eventFD: Int32 = -1
    private var eventSource: DispatchSourceRead?
    private var channel: HAPChannel?
    private var plain = Data()
    private var cseq = 0
    private var url = ""
    private var feedback: DispatchSourceTimer?

    // Côté `queue`
    private var dataFD: Int32 = -1
    private var key = SymmetricKey(size: .bits256)
    private var ready = false
    private var stopped = false
    private var pending = Data()
    /// Numéro de séquence sur 23 bits (comme l'iPhone).
    private var seq: UInt32 = UInt32.random(in: 0...0x3F_FFFF)
    /// Horodatage RTP du prochain paquet.
    private var head: UInt32 = 0
    /// Une nouvelle ancre est nécessaire avant le prochain paquet (après un vidage).
    private var needsAnchor = false
    private var writeFailed = false
    private let rtpBase = UInt32.random(in: 0...UInt32.max)
    private let clockBase = DispatchTime.now().uptimeNanoseconds
    private let ssrc = UInt32.random(in: 1...UInt32.max)
    private var counter: UInt64 = 0
    private(set) var sentPackets = 0
    private var peered = false

    init(host: String, port: UInt16 = 7000, latency: Double = 2.0) {
        self.host = host
        self.port = port
        self.latency = latency
    }

    // MARK: - Cycle de vie

    func start(name: String) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            rtsp.async {
                do { try self.handshake(name: name); c.resume() } catch { self.closeSockets(); c.resume(throwing: error) }
            }
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true; ready = false
        }
        rtsp.async { [self] in
            if channel != nil, !url.isEmpty { _ = try? request("TEARDOWN", url) }
            closeSockets()
        }
    }

    private func closeSockets() {
        established = false
        feedback?.cancel(); feedback = nil
        eventSource?.cancel(); eventSource = nil
        if fd >= 0 { Darwin.close(fd); fd = -1 }
        channel = nil
        if peered { PTPClock.shared.remove(peer: host); peered = false }
        queue.async { [self] in
            ready = false
            if dataFD >= 0 { Darwin.close(dataFD); dataFD = -1 }
        }
    }

    // MARK: - Audio

    /// PCM 16 bits stéréo 44,1 kHz petit-boutiste. Les données reçues avant la fin de la connexion sont gardées (5 s au plus).
    func write(_ pcm: Data) {
        queue.async { [self] in
            guard !stopped else { return }
            pending.append(pcm)
            let limit = Int(Self.sampleRate) * 4 * 5
            if !ready {
                if pending.count > limit { pending.removeFirst(pending.count - limit) }
                return
            }
            drain()
        }
    }

    /// Pause ou changement de piste : l'enceinte jette tout ce qu'elle n'a pas encore joué.
    func flush() {
        queue.async { [self] in
            pending.removeAll()
            guard ready else { return }
            let s = seq, t = head
            needsAnchor = true
            rtsp.async { [self] in
                do {
                    _ = try request("SETRATEANCHORTIME", url, body: Self.plistData(["rate": 0]), type: "application/x-apple-binary-plist")
                    _ = try request("FLUSHBUFFERED", url, body: Self.plistData(["flushUntilSeq": Int(s), "flushUntilTS": Int(t)]),
                                    type: "application/x-apple-binary-plist")
                } catch { log?("AirPlay 2 → Sonos : FLUSH refusé (\(error.localizedDescription))") }
            }
        }
    }

    /// Volume AirPlay (dB : -30…0, -144 = muet). Pendant une session AirPlay, l'enceinte suit ce volume
    /// plutôt que celui réglé par UPnP. Mis en file après la connexion si elle est en cours.
    func setVolume(db: Float) {
        rtsp.async { [self] in
            wantedVolume = db
            if established { sendVolume() }
        }
    }

    private func sendVolume() {
        guard let db = wantedVolume else { return }
        let body = Data(String(format: "volume: %.6f\r\n", db).utf8)
        do { try request("SET_PARAMETER", url, body: body, type: "text/parameters") }
        catch { log?("AirPlay 2 → Sonos : volume refusé (\(error.localizedDescription))") }
    }

    // MARK: - Titre, pochette, progression (affichés par l'app Sonos)

    func setInfo(title: String?, artist: String?, album: String?) {
        rtsp.async { [self] in
            wantedInfo = (title, artist, album)
            if established { sendInfo() }
        }
    }

    func setArtwork(_ data: Data) {
        rtsp.async { [self] in
            wantedArtwork = data
            if established { sendArtwork() }
        }
    }

    func setProgress(elapsed: Double, duration: Double) {
        // Lecture de `head` sans attendre la file audio, qui peut rester bloquée sur une écriture.
        queue.async { [self] in
            let current = head
            rtsp.async { [self] in
                guard established, duration > 0 else { return }
                let first = current &- UInt32(max(0, elapsed) * Self.sampleRate)
                let last = first &+ UInt32(duration * Self.sampleRate)
                let body = Data("progress: \(first)/\(current)/\(last)\r\n".utf8)
                _ = try? request("SET_PARAMETER", url, body: body, type: "text/parameters", headers: ["RTP-Info": "rtptime=\(current)"])
            }
        }
    }

    private func sendInfo() {
        guard let info = wantedInfo else { return }
        func item(_ tag: String, _ value: Data) -> Data {
            var d = Data(tag.utf8)
            d.appendBE(UInt32(value.count))
            d.append(value)
            return d
        }
        var items = Data()
        if let v = info.title { items.append(item("minm", Data(v.utf8))) }
        if let v = info.artist { items.append(item("asar", Data(v.utf8))) }
        if let v = info.album { items.append(item("asal", Data(v.utf8))) }
        guard !items.isEmpty else { return }
        do { try request("SET_PARAMETER", url, body: item("mlit", items), type: "application/x-dmap-tagged", headers: rtpInfo()) }
        catch { log?("AirPlay 2 → Sonos : titre refusé (\(error.localizedDescription))") }
    }

    private func sendArtwork() {
        guard let art = wantedArtwork, !art.isEmpty else { return }
        let type = art.starts(with: [0x89, 0x50]) ? "image/png" : "image/jpeg"
        do { try request("SET_PARAMETER", url, body: art, type: type, headers: rtpInfo()) }
        catch { log?("AirPlay 2 → Sonos : pochette refusée (\(error.localizedDescription))") }
    }

    private func rtpInfo() -> [String: String] { ["RTP-Info": "rtptime=\(queue.sync { head })"] }

    private var nowRTP: UInt32 {
        rtpBase &+ UInt32(truncatingIfNeeded: Int64(Double(DispatchTime.now().uptimeNanoseconds - clockBase) / 1e9 * Self.sampleRate))
    }

    /// Corps d'un SETRATEANCHORTIME : « l'échantillon `rtp` est joué à l'instant PTP présent + latence ».
    private func anchorBody(rtp: UInt32, delay: Double) throws -> Data {
        let play = PTPClock.now + delay
        let secs = floor(play)
        let frac = UInt64(min(play - secs, 0.999_999_999) * 18_446_744_073_709_551_615.0)
        return try Self.plistData([
            "rate": 1, "rtpTime": Int(rtp), "networkTimeSecs": Int(secs), "networkTimeFlags": 0,
            "networkTimeFrac": NSNumber(value: Int64(bitPattern: frac)),   // l'iPhone l'envoie signé
            "networkTimeTimelineID": NSNumber(value: PTPClock.shared.clockID),
        ])
    }

    private func drain() {
        let bytes = Self.framesPerPacket * 4
        guard pending.count >= bytes else { return }
        // Trou (pause, piste suivante, réseau) : les paquets suivants arriveraient en retard sur l'ancre, on en pose une nouvelle.
        let behind = Int32(bitPattern: nowRTP &- head)
        if needsAnchor || behind > Int32(max(0.3, latency * 0.6) * Self.sampleRate) {
            needsAnchor = false
            head = nowRTP
            if let body = try? anchorBody(rtp: head, delay: latency) {
                rtsp.async { [self] in
                    do { _ = try request("SETRATEANCHORTIME", url, body: body, type: "application/x-apple-binary-plist") }
                    catch { log?("AirPlay 2 → Sonos : ancre refusée (\(error.localizedDescription))") }
                }
            }
        }
        var offset = 0
        while pending.count - offset >= bytes {
            let s = pending.startIndex + offset
            send(Data(pending[s..<s + bytes]))
            offset += bytes
        }
        if offset > 0 { pending = Data(pending.dropFirst(offset)) }
    }

    private func send(_ pcm: Data) {
        var header = Data([0x80, UInt8((seq >> 16) & 0x7F), UInt8((seq >> 8) & 255), UInt8(seq & 255)])
        header.appendBE(head)
        header.appendBE(ssrc)
        let nonce = withUnsafeBytes(of: counter.littleEndian) { Data($0) }
        guard let box = try? ChaChaPoly.seal(Self.alac(pcm), using: key, nonce: HAPCrypto.nonce(nonce), authenticating: header[4..<12]) else { return }
        var packet = Data()
        packet.appendBE(UInt16(2 + header.count + box.ciphertext.count + 16 + 8))   // longueur totale, préfixe inclus
        packet.append(header); packet.append(box.ciphertext); packet.append(box.tag); packet.append(nonce)
        if !writeFailed, !writeAll(packet) {
            writeFailed = true
            log?("AirPlay 2 → Sonos : flux audio interrompu (\(String(cString: strerror(errno))))")
        }
        counter += 1
        seq = (seq + 1) & 0x7F_FFFF
        head &+= UInt32(Self.framesPerPacket)
        sentPackets += 1
    }

    private func writeAll(_ data: Data) -> Bool {
        guard dataFD >= 0 else { return false }
        return data.withUnsafeBytes { b in
            var off = 0
            while off < b.count {
                let n = Darwin.write(dataFD, b.baseAddress! + off, b.count - off)
                guard n > 0 else { return false }
                off += n
            }
            return true
        }
    }

    /// Trame ALAC « non compressée » : en-tête de 23 bits, échantillons gros-boutistes, marque de fin.
    static func alac(_ pcm: Data) -> Data {
        var out = [UInt8]()
        out.reserveCapacity(pcm.count + 4)
        var acc: UInt32 = 0, bits = 0
        func put(_ v: UInt32, _ n: Int) {
            acc = acc << n | v
            bits += n
            while bits >= 8 { bits -= 8; out.append(UInt8(truncatingIfNeeded: acc >> bits)) }
            acc &= (1 << bits) - 1
        }
        put(1, 3)  // élément stéréo
        put(0, 4)  // instance
        put(0, 12)
        put(0, 1)  // taille implicite (352)
        put(0, 2)
        put(1, 1)  // non compressé
        pcm.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            var i = 0
            while i + 1 < b.count { put(UInt32(b[i + 1]), 8); put(UInt32(b[i]), 8); i += 2 }
        }
        put(7, 3)  // fin
        if bits > 0 { put(0, 8 - bits) }
        return Data(out)
    }

    // MARK: - Connexion (file `rtsp`)

    private func handshake(name: String) throws {
        fd = try Self.connect(host, port)
        guard let me = SonosClient.localIP(toward: host) else { throw Failure(errorDescription: "adresse locale introuvable") }
        url = "rtsp://\(me)/\(UInt32.random(in: 1...UInt32.max))"

        // Appairage transitoire (code 3939)
        let hkp = ["X-Apple-HKP": "4"]
        let m1 = TLV8.encode([(.method, Data([0])), (.state, Data([1])), (.flags, Data([0x10]))])
        let m2 = TLV8.decode(try request("POST", "/pair-setup", body: m1, type: "application/octet-stream", headers: hkp))
        guard let salt = m2[TLV8.Tag.salt.rawValue], let b = m2[TLV8.Tag.publicKey.rawValue] else {
            throw Failure(errorDescription: "appairage refusé par l'enceinte")
        }
        let srp = SRPClient.proof(salt: salt, B: b, password: "3939")
        let m3 = TLV8.encode([(.state, Data([3])), (.publicKey, srp.A), (.proof, srp.M1)])
        let m4 = TLV8.decode(try request("POST", "/pair-setup", body: m3, type: "application/octet-stream", headers: hkp))
        guard m4[TLV8.Tag.proof.rawValue] == srp.M2 else { throw Failure(errorDescription: "appairage : preuve incorrecte") }
        channel = HAPChannel(secret: srp.K, salt: "Control-Salt",
                             incomingInfo: "Control-Read-Encryption-Key", outgoingInfo: "Control-Write-Encryption-Key")

        // Horloge PTP : on en est le maître, l'enceinte s'y cale (identité annoncée dans le SETUP).
        let clock = PTPClock.shared
        try clock.add(peer: host)
        peered = true

        // SETUP de session, dans l'ordre et avec les champs de l'iPhone. Identifiant d'appareil stable, dérivé du nom.
        var mac = Array(SHA256.hash(data: Data("rSonos/\(name)".utf8)).prefix(6))
        mac[0] = (mac[0] | 0x02) & 0xFE
        let id = mac.map { String(format: "%02X", $0) }.joined(separator: ":")
        let correlation = UUID().uuidString
        let peerInfo: [String: Any] = ["ID": correlation, "ClockID": NSNumber(value: clock.clockID), "DeviceType": 0,
                                       "SupportsClockPortMatchingOverride": 1]
        let session = try plist(request("SETUP", url, body: Self.plistData([
            "deviceID": id, "macAddress": id, "sessionUUID": UUID().uuidString, "name": name,
            "timingProtocol": "PTP", "timingPeerInfo": peerInfo, "timingPeerList": [peerInfo], "asyncPTPClockConfig": 1,
            "groupUUID": UUID().uuidString, "sessionCorrelationUUID": correlation, "isMultiSelectAirPlay": 1,
            "supportsGroupCohesion": 1, "groupContainsGroupLeader": 0, "senderSupportsRelay": 1, "statsCollectionEnabled": 0,
            "updateSessionRequest": 0, "combinedGetInfoWithControlSetup": 1,
            "model": "Mac14,2", "osName": "Mac OS X", "osVersion": "27.2.1", "sourceVersion": "1005.13.1",
        ]), type: "application/x-apple-binary-plist"))
        if let eventPort = (session["eventPort"] as? NSNumber)?.uint16Value, eventPort > 0 { openEvents(eventPort) }
        _ = try request("RECORD", url)
        let peers = try PropertyListSerialization.data(fromPropertyList: [me], format: .binary, options: 0)
        _ = try request("SETPEERS", url, body: peers, type: "application/x-apple-binary-plist")

        // SETUP du flux
        let shk = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let reply = try plist(request("SETUP", url, body: Self.plistData(["streams": [[
            "type": 103, "ct": 2, "audioFormat": 0x40000, "audioMode": "default", "spf": Self.framesPerPacket, "sr": 44100,
            "shk": shk, "isMedia": true, "clientID": "com.apple.Music",
            "supportsDynamicStreamID": false, "streamConnectionID": Int(UInt32.random(in: 1...UInt32.max)),
        ] as [String: Any]]]), type: "application/x-apple-binary-plist"))
        guard let stream = (reply["streams"] as? [[String: Any]])?.first, let dp = (stream["dataPort"] as? NSNumber)?.uint16Value else {
            throw Failure(errorDescription: "SETUP du flux sans port")
        }

        // L'enceinte n'accepte l'ancre qu'une fois calée sur notre horloge (une dizaine d'échanges Delay_Req, 3 à 4 s).
        for _ in 0..<160 where clock.requests(from: host) < 3 { Thread.sleep(forTimeInterval: 0.025) }
        // Comme l'iPhone : l'audio d'abord, l'ancre ensuite.
        let data = try Self.connect(host, dp)
        var start: UInt32 = 0
        var delay = latency
        queue.sync {
            guard !stopped else { Darwin.close(data); return }
            key = SymmetricKey(data: shk)
            dataFD = data
            start = nowRTP
            head = start
            needsAnchor = false
            ready = true
            // L'audio qui attendait la connexion part d'un bloc : il sert déjà de réserve à l'enceinte,
            // inutile d'y ajouter toute la latence.
            delay = max(min(0.5, latency), latency - Double(pending.count / 4) / Self.sampleRate)
            drain()
        }

        var anchored = false
        for attempt in 1...60 where !anchored {
            do {
                _ = try request("SETRATEANCHORTIME", url, body: anchorBody(rtp: start, delay: delay), type: "application/x-apple-binary-plist")
                anchored = true
            } catch {
                if attempt == 60 { throw error }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }

        let f = DispatchSource.makeTimerSource(queue: rtsp)
        f.schedule(deadline: .now() + 2, repeating: 2)
        established = true
        sendVolume(); sendInfo(); sendArtwork()
        f.setEventHandler { [weak self] in
            guard let self else { return }
            do { try self.request("POST", "/feedback") } catch {
                self.log?("AirPlay 2 → Sonos : connexion à l'enceinte perdue (\(error.localizedDescription))")
                self.closeSockets()
                self.onLost?()
            }
        }
        f.resume()
        feedback = f
    }

    /// Canal d'évènements : l'enceinte attend qu'on s'y connecte ; son contenu ne nous sert pas.
    private func openEvents(_ port: UInt16) {
        guard let e = try? Self.connect(host, port) else { return }
        eventFD = e
        let src = DispatchSource.makeReadSource(fileDescriptor: e, queue: rtsp)
        src.setEventHandler { [weak src] in
            var buf = [UInt8](repeating: 0, count: 4096)
            if Darwin.read(e, &buf, buf.count) <= 0 { src?.cancel() }
        }
        src.setCancelHandler { Darwin.close(e) }
        src.resume()
        eventSource = src
    }

    @discardableResult
    private func request(_ method: String, _ path: String, body: Data = Data(), type: String? = nil,
                         headers: [String: String] = [:]) throws -> Data {
        guard fd >= 0 else { throw Failure(errorDescription: "connexion fermée") }
        cseq += 1
        var s = "\(method) \(path) RTSP/1.0\r\nCSeq: \(cseq)\r\nUser-Agent: AirPlay/381.13\r\nX-Apple-ProtocolVersion: 1\r\nContent-Length: \(body.count)\r\n"
        if let type { s += "Content-Type: \(type)\r\n" }
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += "\r\n"
        let clear = Data(s.utf8) + body
        let out = channel?.encrypt(clear) ?? clear
        try out.withUnsafeBytes { b in
            var off = 0
            while off < b.count {
                let n = Darwin.write(fd, b.baseAddress! + off, b.count - off)
                guard n > 0 else { throw Failure(errorDescription: "écriture impossible") }
                off += n
            }
        }
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            if let r = plain.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: plain[plain.startIndex..<r.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let length = lines.first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                if plain.distance(from: r.upperBound, to: plain.endIndex) >= length {
                    let end = plain.index(r.upperBound, offsetBy: length)
                    let content = Data(plain[r.upperBound..<end])
                    plain = Data(plain[end...])
                    guard lines[0].contains(" 200") else { throw Failure(errorDescription: "\(method) \(path) → \(lines[0])") }
                    return content
                }
            }
            let n = Darwin.read(fd, &buf, buf.count)
            guard n > 0 else { throw Failure(errorDescription: "\(method) \(path) : pas de réponse") }
            let d = Data(buf[0..<n])
            if let channel {
                guard let p = channel.decrypt(d) else { throw Failure(errorDescription: "trame chiffrée invalide") }
                plain.append(p)
            } else {
                plain.append(d)
            }
        }
    }

    private func plist(_ d: Data) throws -> [String: Any] {
        (try PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any] ?? [:]
    }

    private static func plistData(_ d: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: d, format: .binary, options: 0)
    }

    private static func connect(_ host: String, _ port: UInt16) throws -> Int32 {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &a.sin_addr) == 1 else { throw Failure(errorDescription: "adresse invalide \(host)") }
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { throw Failure(errorDescription: "socket impossible") }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else {
            Darwin.close(s)
            throw Failure(errorDescription: "pas d'AirPlay à \(host):\(port)")
        }
        return s
    }
}

nonisolated private extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ v: T) {
        Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) }
    }
}
