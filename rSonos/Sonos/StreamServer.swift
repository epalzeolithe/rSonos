import Foundation
import Network

/// Flux HTTP **WAV sans perte** (PCM 16 bits / 44,1 kHz) lu par l'enceinte Sonos, un par groupe.
///
/// Le flux est cadencé par l'horloge du Mac et complété par du silence quand l'émetteur n'envoie rien :
/// l'enceinte n'est jamais à sec (elle s'arrête sinon), une pause ou un changement de piste ne coupe pas le flux,
/// et la réserve de l'enceinte — donc la latence — reste égale à ce qu'on lui a envoyé d'avance (`prefill`).
nonisolated final class StreamServer {
    struct Stats {
        /// Audio en attente côté Mac (s).
        var buffered = 0.0
        /// Silences insérés faute d'audio pendant la lecture (nombre).
        var underruns = 0
        /// Audio écarté pour rattraper le retard (s).
        var dropped = 0.0
        var connected = false
    }

    static let sampleRate = 44100
    private static let bytesPerFrame = 4
    /// Réserve d'absorption de la gigue du réseau entre l'émetteur et le Mac.
    private static let jitterFrames = sampleRate / 10
    private static let replayWindow: UInt64 = 2_000_000_000

    let port: UInt16
    private let queue: DispatchQueue
    private var listener: NWListener?
    private var client: NWConnection?
    private var timer: DispatchSourceTimer?
    private var fifo = Data()
    private var priming = true
    private var active = false
    private var start: UInt64 = 0
    private var sentFrames = 0
    private var inFlight = 0
    private var underruns = 0
    private var droppedFrames = 0
    /// Audio parti vers la connexion courante dans ses premières secondes : à renvoyer si l'enceinte la remplace.
    private var history = Data()
    /// Silence envoyé d'avance à la connexion : marge contre les coupures Wi-Fi, ajoutée à la latence.
    private var prefill = 0.4
    var log: ((String) -> Void)?

    init(port: UInt16) {
        self.port = port
        queue = DispatchQueue(label: "stream.\(port)", qos: .userInteractive)
    }

    var path: String { "/rsonos.wav" }

    func setPrefill(_ seconds: Double) { queue.async { self.prefill = max(0, min(5, seconds)) } }

    var stats: Stats {
        queue.sync {
            Stats(buffered: Double(fifo.count / Self.bytesPerFrame) / Double(Self.sampleRate), underruns: underruns,
                  dropped: Double(droppedFrames) / Double(Self.sampleRate), connected: client != nil)
        }
    }

    /// Fichiers annexes servis sur le même port (pochette).
    private var artwork = Data()
    func setArtwork(_ data: Data) { queue.async { self.artwork = data } }

    /// Sur la file du serveur : un `stopHTTP` encore en attente ne doit pas effacer l'écoute qu'on ouvre.
    func startHTTP() throws {
        try queue.sync {
            guard listener == nil else { return }
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self, weak l] st in
                guard let self, case .failed(let e) = st else { return }
                self.log?("Serveur de flux (port \(self.port)) : \(e.localizedDescription)")
                // Écoute perdue : le prochain démarrage du relais la rouvrira.
                if let l, self.listener === l { l.cancel(); self.listener = nil }
            }
            l.start(queue: queue)
            listener = l
        }
    }

    func stopHTTP() {
        queue.async { [self] in
            endLocked()
            listener?.cancel(); listener = nil
        }
    }

    // MARK: Session

    func begin() {
        queue.async { [self] in
            active = true
            fifo.removeAll(); priming = true
            underruns = 0; droppedFrames = 0
            history.removeAll()
        }
    }

    /// Pause ou changement de piste : ce qui n'est pas encore parti vers l'enceinte est jeté.
    func clear() { queue.async { [self] in fifo.removeAll(); history.removeAll(); priming = true } }

    func end() { queue.async { [self] in endLocked() } }

    /// Ferme la connexion de l'enceinte (avant un Stop, qu'un flux ouvert retarderait).
    func dropClient() { queue.async { [self] in closeClient() } }

    func write(_ pcm: Data) {
        queue.async { [self] in
            guard active else { return }
            fifo.append(pcm)
            // Garde-fou : on ne laisse jamais le retard s'accumuler au-delà de quelques secondes.
            let cap = Self.sampleRate * 5
            let frames = fifo.count / Self.bytesPerFrame
            if frames > cap { discard(frames - cap / 2) }
            // Sans enceinte connectée, seule la toute fin est utile.
            else if client == nil, frames > Self.sampleRate { discard(frames - Self.sampleRate) }
        }
    }

    private func discard(_ frames: Int) {
        fifo.removeFirst(min(fifo.count, frames * Self.bytesPerFrame))
        droppedFrames += frames
    }

    private func endLocked() {
        active = false
        fifo.removeAll()
        closeClient()
    }

    private func closeClient() {
        timer?.cancel(); timer = nil
        client?.cancel(); client = nil
        inFlight = 0
    }

    // MARK: HTTP

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data else { c.cancel(); return }
            let request = String(decoding: data, as: UTF8.self)
            let parts = request.prefix { $0 != "\r" }.split(separator: " ")
            guard parts.count >= 2, parts[0] == "GET" || parts[0] == "HEAD" else { c.cancel(); return }
            let head = parts[0] == "HEAD"
            if parts[1].hasPrefix("/art") { self.serveArtwork(c, head: head); return }
            var out = Data("HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n".utf8)
            if head || !self.active {
                c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
                return
            }
            // L'enceinte ouvre souvent plusieurs connexions de suite : seule la dernière reçoit l'audio,
            // et on lui renvoie ce qui était parti vers la précédente pour ne pas perdre le début.
            if self.client != nil, DispatchTime.now().uptimeNanoseconds - self.start < Self.replayWindow {
                self.fifo = self.history + self.fifo
            }
            self.history.removeAll()
            self.closeClient()
            self.client = c
            // L'audio qui attend la connexion est gardé (début du morceau), dans la limite de 0,8 s.
            let limit = Self.sampleRate * 8 / 10
            if self.fifo.count / Self.bytesPerFrame > limit { self.discard(self.fifo.count / Self.bytesPerFrame - limit) }
            // Il sert aussi de réserve à l'enceinte : le silence d'avance est réduit d'autant, sans latence en plus.
            let waiting = Double(self.fifo.count / Self.bytesPerFrame) / Double(Self.sampleRate)
            out.append(Self.wavHeader)
            out.append(Data(count: Int(max(0, self.prefill - waiting) * Double(Self.sampleRate)) * Self.bytesPerFrame))
            if !self.fifo.isEmpty {
                out.append(self.fifo)
                self.history.append(self.fifo)
                self.fifo.removeAll()
            }
            self.send(out, on: c)
            self.startPacing()
            self.log?("Flux : l'enceinte est connectée (réserve \(String(format: "%.1f", self.prefill)) s)")
        }
    }

    private func serveArtwork(_ c: NWConnection, head: Bool) {
        let type = artwork.starts(with: [0x89, 0x50]) ? "image/png" : "image/jpeg"
        let status = artwork.isEmpty ? "404 Not Found" : "200 OK"
        var out = Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(artwork.count)\r\nConnection: close\r\n\r\n".utf8)
        if !head { out.append(artwork) }
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }

    static var wavHeader: Data {
        var d = Data("RIFF".utf8)
        func le32(_ x: UInt32) { withUnsafeBytes(of: x.littleEndian) { d.append(contentsOf: $0) } }
        func le16(_ x: UInt16) { withUnsafeBytes(of: x.littleEndian) { d.append(contentsOf: $0) } }
        le32(0xFFFF_FFFF); d.append(Data("WAVEfmt ".utf8)); le32(16); le16(1); le16(2); le32(44100); le32(176_400); le16(4); le16(16)
        d.append(Data("data".utf8)); le32(0xFFFF_FFFF)
        return d
    }

    // MARK: Cadencement

    private func startPacing() {
        start = DispatchTime.now().uptimeNanoseconds
        sentFrames = 0
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.step() }
        t.resume()
        timer = t
    }

    private func step() {
        guard let c = client else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        var due = Int(Double(now - start) / 1e9 * Double(Self.sampleRate)) - sentFrames
        // Le Mac a été suspendu : on repart de maintenant plutôt que d'envoyer une rafale.
        if due > Self.sampleRate { start = now; sentFrames = 0; due = Self.sampleRate / 100 }
        guard due > 0 else { return }

        if priming, fifo.count / Self.bytesPerFrame >= Self.jitterFrames { priming = false }
        var chunk = Data(capacity: due * Self.bytesPerFrame)
        if !priming {
            // Retard accumulé (rafale de l'émetteur, horloges qui dérivent) : on le résorbe dans les silences seulement.
            let block = Self.sampleRate / 100
            while fifo.count / Self.bytesPerFrame > Self.jitterFrames * 3, Self.isSilent(fifo.prefix(block * Self.bytesPerFrame)) {
                discard(block)
            }
            let take = min(due * Self.bytesPerFrame, fifo.count)
            chunk.append(fifo.prefix(take))
            if now - start < Self.replayWindow { history.append(fifo.prefix(take)) } else if !history.isEmpty { history.removeAll() }
            fifo.removeFirst(take)
            if take < due * Self.bytesPerFrame { priming = true; underruns += 1 }
        }
        if chunk.count < due * Self.bytesPerFrame { chunk.append(Data(count: due * Self.bytesPerFrame - chunk.count)) }
        sentFrames += due
        // L'enceinte ne lit plus : inutile d'empiler en mémoire.
        if inFlight < Self.sampleRate * Self.bytesPerFrame * 4 { send(chunk, on: c) }
    }

    private static func isSilent(_ d: Data) -> Bool {
        d.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).allSatisfy { $0 > -8 && $0 < 8 }
        }
    }

    private func send(_ data: Data, on c: NWConnection) {
        inFlight += data.count
        c.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, self.client === c else { return }
            self.inFlight -= data.count
            if error != nil { self.closeClient() }
        })
    }
}
