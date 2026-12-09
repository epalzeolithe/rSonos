import CryptoKit
import Foundation
import Observation

/// Chemin du son entre l'appareil Apple et le groupe Sonos.
nonisolated enum RelayMode: String, CaseIterable, Identifiable {
    case airplay1, airplay2, hybrid

    var id: String { rawValue }
    var label: String {
        switch self {
        case .airplay1: "AirPlay 1"
        case .airplay2: "AirPlay 2"
        case .hybrid: "Hybride"
        }
    }
    var explanation: String {
        switch self {
        case .airplay1: "Réception AirPlay 1 sans perte, envoi en flux WAV sans perte."
        case .airplay2: "Réception et envoi directs en AirPlay 2 (l'iPhone envoie en AAC)."
        case .hybrid: "Réception AirPlay 1 sans perte, envoi direct en AirPlay 2."
        }
    }
    var receivesAirPlay2: Bool { self == .airplay2 }
    var sendsAirPlay2: Bool { self != .airplay1 }
}

/// Un relais AirPlay → un groupe Sonos : récepteur annoncé sous le nom du groupe, sortie vers l'enceinte,
/// volume, pause, titre et pochette.
@Observable
final class GroupRelay: Identifiable {
    enum State: Equatable { case stopped, starting, running, failed(String) }

    /// UUID du coordinateur Sonos.
    let id: String
    private(set) var name: String
    private(set) var ip: String
    private(set) var detail: String
    /// Numéro d'emplacement : décale les ports (RTSP 7500+n, flux 7600+n).
    let slot: Int
    let deviceID: String
    var port: UInt16 { UInt16(7500 + slot) }
    var streamPort: UInt16 { UInt16(7600 + slot) }

    var mode: RelayMode {
        didSet {
            guard mode != oldValue else { return }
            UserDefaults.standard.set(mode.rawValue, forKey: "mode.\(id)")
            restartIfNeeded()
        }
    }
    /// Volume Sonos atteint quand le curseur de l'iPhone est au maximum.
    var maxVolume: Int {
        didSet { UserDefaults.standard.set(maxVolume, forKey: "maxVolume.\(id)"); announceVolume() }
    }

    var state: State = .stopped
    private(set) var streaming = false
    private(set) var paused = false
    private(set) var clientName = ""
    private(set) var title: String?
    private(set) var artist: String?
    private(set) var album: String?
    private(set) var artwork: Data?
    private(set) var duration: Double?
    private var progressBase: Double?
    private var progressDate = Date()
    private(set) var sonosStatus = ""
    /// Volume du groupe Sonos (0–100), nil tant qu'il n'a pas été lu.
    private(set) var volume: Int?
    /// L'émetteur peut être piloté (lecture/pause, suivant, précédent).
    private(set) var canControl = false

    @ObservationIgnored private let engine: GroupEngine
    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private var remote: DACPRemote?
    @ObservationIgnored private var announced: (name: String, mode: RelayMode)?
    // Sortie « flux WAV »
    @ObservationIgnored private var playingIP: String?
    @ObservationIgnored private var sonosStarted = false
    @ObservationIgnored private var sonosTakenOver = false
    @ObservationIgnored private var shownTitle: String?
    @ObservationIgnored private var lastFlush = Date.distantPast
    @ObservationIgnored private var stoppedPolls = 0
    @ObservationIgnored private var sonosCommand: Task<Void, Never>?
    @ObservationIgnored private var pauseTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    // Sortie AirPlay 2
    @ObservationIgnored private var senderTimeout: Task<Void, Never>?
    /// Session AirPlay 2 gardée ouverte entre deux lectures : adresse du média qu'affiche alors l'enceinte.
    @ObservationIgnored private var warmURI: String?
    /// La session ouverte vient d'une lecture précédente (et non d'une connexion en cours).
    @ObservationIgnored private var senderKept = false
    private static let warmDuration: Duration = .seconds(300)
    // Volume
    @ObservationIgnored private var pendingVolume: Int?
    @ObservationIgnored private var sendingVolume = false

    var receiverName: String { name + (model?.nameSuffix ?? "") }
    var isActive: Bool { state == .running || state == .starting }

    var statusText: String {
        if streaming { return (paused ? "En pause — " : "Reçoit de ") + clientName }
        switch state {
        case .stopped: return "Arrêté"
        case .starting: return "Démarrage…"
        case .running: return "Visible dans le menu AirPlay"
        case .failed(let m): return "Erreur : \(m)"
        }
    }

    /// Tampon et incidents du flux WAV, pour le diagnostic.
    var streamDiagnostics: String? {
        guard streaming, mode == .airplay1 else { return nil }
        let s = engine.stream.stats
        return String(format: "tampon %.2f s · %d coupure(s) · %.2f s rattrapées", s.buffered, s.underruns, s.dropped)
    }

    init(speaker: SonosSpeaker, slot: Int, model: AppModel) {
        id = speaker.uuid; name = speaker.name; ip = speaker.ip; detail = speaker.detail
        self.slot = slot
        self.model = model
        let d = UserDefaults.standard
        mode = d.string(forKey: "mode.\(speaker.uuid)").flatMap(RelayMode.init) ?? .airplay1
        maxVolume = d.object(forKey: "maxVolume.\(speaker.uuid)") as? Int ?? 100
        // Identifiant réseau stable propre au groupe (adresse « MAC » locale dérivée de l'UUID).
        var b = Array(SHA256.hash(data: Data("rSonos.\(speaker.uuid)".utf8)).prefix(6))
        b[0] = (b[0] | 0x02) & 0xFE
        deviceID = b.map { String(format: "%02X", $0) }.joined(separator: ":")
        engine = GroupEngine(streamPort: UInt16(7600 + slot))
        engine.group = self
        engine.stream.log = { [weak self] t in Task { @MainActor in self?.append(t) } }
    }

    func append(_ text: String) { model?.append("[\(name)] \(text)") }

    // MARK: - Cycle de vie

    func start() {
        guard !isActive else { return }
        do { try engine.stream.startHTTP() } catch { append("Serveur de flux : \(error.localizedDescription)") }
        startReceiver()
        refreshVolume()
    }

    /// L'iPhone envoie très en avance en AirPlay 2 : on fait suivre à l'enceinte autant que possible.
    func updateLead() { engine.server2.setLead((model?.latencyAirPlay2 ?? 2) + 1.5) }

    private func startReceiver() {
        let n = receiverName
        announced = (n, mode)
        state = .starting
        if mode.receivesAirPlay2 {
            updateLead()
            engine.server2.start(name: n, deviceID: deviceID, port: port)
        } else {
            engine.server.start(name: n, deviceID: deviceID, port: port)
        }
        append("Annonce de « \(n) » (\(mode.label), port \(port))")
    }

    /// Relance le récepteur si le nom ou le mode a changé.
    func restartIfNeeded() {
        guard let a = announced, a.name != receiverName || a.mode != mode else { return }
        if streaming { sessionEnded() }
        dropSender()
        if a.mode.receivesAirPlay2 { engine.server2.stop() } else { engine.server.stop() }
        startReceiver()
    }

    /// Mise à jour après une redécouverte (renommage, nouvelle adresse du coordinateur).
    func update(from s: SonosSpeaker) {
        if ip != s.ip { ip = s.ip }
        if detail != s.detail { detail = s.detail }
        if name != s.name { name = s.name; restartIfNeeded() }
        refreshVolume()
    }

    func stop() {
        announced = nil
        if streaming { sessionEnded() }
        dropSender()
        engine.server.stop()
        engine.server2.stop()
        engine.stream.stopHTTP()
        state = .stopped
    }

    /// Avant de quitter : arrête l'enceinte si elle joue encore notre flux, puis le récepteur.
    func stopForQuit() async {
        let direct = engine.sender != nil
        let target = playingIP
        let marker = ":\(streamPort)/"
        stop()
        if direct { try? await Task.sleep(for: .milliseconds(600)) } // le temps d'envoyer TEARDOWN
        if let target { await SonosClient.stopIfPlaying(marker: marker, on: target) }
    }

    fileprivate func receiverState(_ st: RAOPServer.State, airplay2: Bool) {
        guard mode.receivesAirPlay2 == airplay2, announced != nil else { return }
        switch st {
        case .stopped: state = .stopped
        case .starting: state = .starting
        case .running: state = .running
        case .failed(let e): state = .failed(e); append("Erreur : \(e)")
        }
    }

    // MARK: - Session

    /// L'émetteur s'apprête à jouer : on ouvre déjà la liaison AirPlay 2, qui demande une à deux secondes.
    fileprivate func preparing(client: String) {
        guard mode.sendsAirPlay2, !streaming, engine.sender == nil else { return }
        connectSender()
        senderTimeout?.cancel()
        senderTimeout = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled, !streaming { dropSender() }
        }
    }

    fileprivate func sessionStarted(client: String) {
        senderTimeout?.cancel()
        streaming = true; paused = false; clientName = client
        title = nil; artist = nil; album = nil; artwork = nil
        progressBase = nil; duration = nil; shownTitle = nil
        sonosTakenOver = false; sonosStarted = false; stoppedPolls = 0
        lastFlush = .distantPast
        append("Lecture depuis \(client)")
        if mode.sendsAirPlay2 {
            if engine.sender == nil { connectSender() } else if senderKept { reuseSender() }
            return
        }
        engine.stream.setPrefill(model?.prefill ?? 0.4)
        engine.stream.setArtwork(Data())
        engine.stream.begin()
        // Court délai : le titre arrive juste après le début de la lecture.
        startSonos(after: .milliseconds(250))
        startWatchdog()
    }

    fileprivate func sessionEnded() {
        let wasStreaming = streaming
        streaming = false; paused = false
        remote = nil; canControl = false
        pauseTask?.cancel(); refreshTask?.cancel(); watchdog?.cancel(); senderTimeout?.cancel()
        sonosStatus = ""
        title = nil; artist = nil; album = nil; artwork = nil; progressBase = nil; duration = nil
        if wasStreaming { append("Lecture terminée") }
        if engine.sender != nil { keepSenderWarm(); return }
        let stats = engine.stream.stats
        if wasStreaming, !mode.sendsAirPlay2 {
            append(String(format: "Flux : %d coupure(s), %.2f s rattrapées", stats.underruns, stats.dropped))
        }
        engine.stream.end()
        guard let target = playingIP else { return }
        playingIP = nil
        sonosStarted = false
        let marker = ":\(streamPort)/"
        enqueue { await SonosClient.stopIfPlaying(marker: marker, on: target) }
    }

    // MARK: - Sortie « flux WAV »

    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = sonosCommand
        sonosCommand = Task {
            await previous?.value
            await work()
        }
    }

    /// (Re)lance la lecture du flux sur le coordinateur du groupe, avec le titre et la pochette du moment.
    private func startSonos(after delay: Duration = .zero) {
        sonosStarted = true
        enqueue { [self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard streaming else { return }
            let target = await SonosClient.coordinatorIP(for: ip)
            guard let me = SonosClient.localIP(toward: target) else { sonosStatus = "Enceinte injoignable"; return }
            playingIP = target
            let uri = "http://\(me):\(streamPort)\(engine.stream.path)"
            let art = artwork.map { "http://\(me):\(streamPort)/art?v=\($0.count)" }
            shownTitle = title
            let metadata = SonosClient.didl(uri: uri, title: title ?? receiverName, artist: artist, album: album, artworkURI: art)
            let begin = Date()
            do {
                try await SonosClient.play(uri: uri, metadata: metadata, on: target)
                sonosStatus = "Lecture sur Sonos (flux WAV)"
                append(String(format: "Sonos : lecture demandée en %.2f s", Date().timeIntervalSince(begin)))
                flushVolume()
            } catch {
                sonosStatus = "Erreur Sonos"
                sonosStarted = false
                append("Sonos : \(error.localizedDescription)")
            }
        }
    }

    private func stopSonos() {
        guard let target = playingIP, sonosStarted else { return }
        sonosStarted = false
        engine.stream.dropClient()
        let marker = ":\(streamPort)/"
        enqueue { await SonosClient.stopIfPlaying(marker: marker, on: target) }
    }

    /// Changement de piste manuel : l'app Sonos n'apprend un nouveau titre qu'en relançant le flux.
    private func refreshSonosTitle() {
        guard model?.refreshTitleOnSkip == true, !mode.sendsAirPlay2, streaming, !paused, sonosStarted,
              Date().timeIntervalSince(lastFlush) < 4, title != nil, title != shownTitle else { return }
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(for: .milliseconds(500)) // laisse arriver la pochette
            guard !Task.isCancelled, streaming, !paused, title != shownTitle else { return }
            startSonos()
        }
    }

    /// Surveille l'enceinte : pause depuis Sonos, arrêt inattendu, autre source.
    private func startWatchdog() {
        watchdog?.cancel()
        watchdog = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, streaming, !paused, sonosStarted, !sonosTakenOver, let target = playingIP,
                      let t = await SonosClient.transport(on: target), !Task.isCancelled, !paused, sonosStarted else { continue }
                if !t.uri.isEmpty, !t.uri.contains(":\(streamPort)/") {
                    sonosTakenOver = true
                    sonosStatus = "Enceinte reprise par une autre source"
                    append("Sonos : une autre source a pris la main, on ne la lui dispute pas")
                } else if t.state == "PAUSED_PLAYBACK" {
                    append("Sonos : pause demandée sur l'enceinte")
                    stopSonos()
                    remote?.send(.pause) { [weak self] m in Task { @MainActor in self?.append(m) } }
                } else if t.state == "STOPPED" {
                    stoppedPolls += 1
                    if stoppedPolls == 2 { append("Sonos : arrêt inattendu, relance"); startSonos() }
                } else {
                    stoppedPolls = 0
                }
            }
        }
    }

    // MARK: - Sortie AirPlay 2

    private func connectSender() {
        guard engine.sender == nil, let model else { return }
        let target = ip
        let sender = AirPlay2Sender(host: target, latency: mode == .airplay2 ? model.latencyAirPlay2 : model.latencyHybrid)
        sender.log = { [weak self] t in Task { @MainActor in self?.append(t) } }
        sender.onLost = { [weak self, weak sender] in
            Task { @MainActor in
                guard let self, let sender, self.engine.sender === sender else { return }
                // Souvent l'enceinte a été reprise par une autre source : on ne la lui dispute pas.
                // La prochaine reprise de lecture (pause puis lecture sur l'iPhone) rouvrira la session.
                self.dropSender()
                self.sonosStatus = "Session AirPlay 2 interrompue par l'enceinte"
            }
        }
        engine.sender = sender
        sonosStatus = "Connexion AirPlay 2…"
        let begin = Date()
        Task {
            do {
                try await sender.start(name: receiverName)
                guard engine.sender === sender else { sender.stop(); return }
                playingIP = target
                sonosStatus = "Lecture sur Sonos (AirPlay 2 direct)"
                append(String(format: "AirPlay 2 → Sonos : connecté en %.2f s, latence %.1f s", Date().timeIntervalSince(begin), sender.latency))
                pushToSender()
                flushVolume()
            } catch {
                guard engine.sender === sender else { return }
                dropSender()
                sonosStatus = "Erreur AirPlay 2 — essayez le mode AirPlay 1"
                append("AirPlay 2 → Sonos : \(error.localizedDescription)")
            }
        }
    }

    /// Fin de lecture : la session avec l'enceinte reste ouverte, en pause. La lecture suivante démarre alors
    /// sans les secondes de connexion et de calage d'horloge.
    private func keepSenderWarm() {
        guard let sender = engine.sender else { return }
        // Connexion pas encore établie : rien à conserver.
        guard let target = playingIP else { dropSender(); return }
        sender.flush()
        warmURI = nil
        senderKept = true
        senderTimeout?.cancel()
        senderTimeout = Task {
            let uri = await SonosClient.transport(on: target)?.uri
            guard !Task.isCancelled else { return }
            warmURI = uri
            let deadline = ContinuousClock.now + Self.warmDuration
            // On abandonne la session dès que l'enceinte passe à autre chose.
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, !streaming else { return }
                if let current = await SonosClient.transport(on: target)?.uri, let uri, current != uri { break }
            }
            if !Task.isCancelled, !streaming { dropSender() }
        }
    }

    /// Reprend la session gardée, sauf si l'enceinte est passée à autre chose ou si la latence réglée a changé.
    private func reuseSender() {
        guard let sender = engine.sender, let model else { return }
        guard sender.latency == (mode == .airplay2 ? model.latencyAirPlay2 : model.latencyHybrid),
              let expected = warmURI, let target = playingIP else {
            dropSender(); connectSender(); return
        }
        senderKept = false
        sonosStatus = "Lecture sur Sonos (AirPlay 2 direct)"
        append("AirPlay 2 → Sonos : session réutilisée, sans attente")
        Task {
            let uri = await SonosClient.transport(on: target)?.uri
            guard streaming, engine.sender === sender, let uri, uri != expected else { return }
            append("AirPlay 2 → Sonos : l'enceinte avait changé de source, reconnexion")
            dropSender(); connectSender()
        }
    }

    private func dropSender() {
        guard let sender = engine.takeSender() else { return }
        senderKept = false
        append("AirPlay 2 → Sonos : fin, \(sender.sentPackets) paquets envoyés")
        playingIP = nil
        sender.stop()
    }

    private func pushToSender() {
        guard let sender = engine.sender else { return }
        if title != nil { sender.setInfo(title: title, artist: artist, album: album) }
        if let artwork { sender.setArtwork(artwork) }
    }

    // MARK: - Pause, titre, pochette, progression

    fileprivate func playbackChanged(playing: Bool) {
        if let t = elapsed(at: Date()) { progressBase = t }
        progressDate = Date()
        guard streaming else { paused = !playing; return }
        let wasPaused = paused
        paused = !playing
        if !playing {
            lastFlush = Date()
            engine.sender?.flush()
            guard engine.sender == nil else { return }
            engine.stream.clear()
            // Un changement de piste reprend aussitôt : on ne coupe l'enceinte que si la pause se confirme.
            pauseTask?.cancel()
            pauseTask = Task {
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled, streaming, paused else { return }
                sonosStatus = "En pause"
                stopSonos()
            }
        } else if wasPaused {
            pauseTask?.cancel()
            guard !mode.sendsAirPlay2 else {
                if engine.sender == nil { connectSender() }
                return
            }
            if !sonosStarted { sonosTakenOver = false; startSonos() } else { refreshSonosTitle() }
        }
    }

    fileprivate func setMetadata(title: String?, artist: String?, album: String?) {
        let changed = title != self.title || artist != self.artist || album != self.album
        guard changed else { return }
        if title != self.title { artwork = nil }
        self.title = title; self.artist = artist; self.album = album
        engine.sender?.setInfo(title: title, artist: artist, album: album)
        refreshSonosTitle()
    }

    fileprivate func setArtwork(_ data: Data) {
        artwork = data
        engine.stream.setArtwork(data)
        engine.sender?.setArtwork(data)
    }

    fileprivate func setProgress(elapsed: Double, duration: Double?) {
        progressBase = elapsed
        progressDate = Date()
        if let duration { self.duration = duration }
        if let d = self.duration { engine.sender?.setProgress(elapsed: elapsed, duration: d) }
    }

    func elapsed(at now: Date) -> Double? {
        guard let base = progressBase else { return nil }
        let t = base + (paused ? 0 : now.timeIntervalSince(progressDate))
        return max(0, duration.map { min(t, $0) } ?? t)
    }

    // MARK: - Télécommande

    fileprivate func setRemote(_ r: DACPRemote) { remote = r; canControl = true }

    func control(_ command: DACPRemote.Command) {
        remote?.send(command) { [weak self] t in Task { @MainActor in self?.append(t) } }
    }

    // MARK: - Volume

    /// Volume AirPlay (dB : -30…0, -144 = muet) → volume du groupe Sonos.
    fileprivate func airplayVolume(db: Float) {
        let fraction = db <= -144 ? 0 : max(0, min(1, (db + 30) / 30))
        pendingVolume = Int((fraction * Float(maxVolume)).rounded())
        volume = pendingVolume
        announceVolume()
        flushVolume()
    }

    /// Volume réglé depuis l'app ou la page web.
    func setVolume(_ v: Int) {
        let v = max(0, min(100, v))
        guard v != volume else { return }
        volume = v
        pendingVolume = v
        announceVolume()
        flushVolume()
    }

    /// Volume indiqué à l'iPhone quand il se connecte, pour qu'il ne démarre pas à fond.
    private func announceVolume() {
        guard let volume else { return }
        let fraction = min(1, Float(volume) / Float(max(1, maxVolume)))
        let db = volume == 0 ? -144 : -30 + 30 * fraction
        engine.server.setVolumeDB(db)
        engine.server2.setVolumeDB(db)
    }

    private func refreshVolume() {
        let target = playingIP ?? ip
        Task {
            guard let v = await SonosClient.groupVolume(on: target), !sendingVolume, pendingVolume == nil else { return }
            volume = v
            announceVolume()
        }
    }

    private func flushVolume() {
        guard !sendingVolume else { return }
        sendingVolume = true
        Task {
            while let v = pendingVolume {
                pendingVolume = nil
                // En session AirPlay 2, le volume est aussi transmis dans la session (même échelle).
                engine.sender?.setVolume(db: v == 0 ? -144 : -30 + 30 * Float(v) / 100)
                do { try await SonosClient.setGroupVolume(v, on: playingIP ?? ip) }
                catch { append("Volume Sonos : \(error.localizedDescription)") }
                try? await Task.sleep(for: .milliseconds(100))
            }
            sendingVolume = false
        }
    }
}

/// Pont entre les récepteurs (files réseau) et le relais (thread principal). L'audio ne passe pas par le thread principal.
nonisolated final class GroupEngine: RAOPServerDelegate {
    let server = RAOPServer()
    let server2 = AirPlay2Server()
    let stream: StreamServer
    weak var group: GroupRelay?
    private let lock = NSLock()
    private var _sender: AirPlay2Sender?
    var sender: AirPlay2Sender? {
        get { lock.withLock { _sender } }
        set { lock.withLock { _sender = newValue } }
    }
    func takeSender() -> AirPlay2Sender? {
        lock.withLock { let s = _sender; _sender = nil; return s }
    }

    init(streamPort: UInt16) {
        stream = StreamServer(port: streamPort)
        server.delegate = self
        server2.delegate = self
        server2.onState = { [weak self] st in self?.stateChanged(st, airplay2: true) }
    }

    /// File principale (et non `Task`) : l'ordre des événements d'un récepteur doit être conservé.
    private func main(_ f: @escaping @MainActor (GroupRelay) -> Void) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { if let g = self?.group { f(g) } }
        }
    }

    func raopServerStateChanged(_ state: RAOPServer.State) { stateChanged(state, airplay2: false) }
    private func stateChanged(_ state: RAOPServer.State, airplay2: Bool) { main { $0.receiverState(state, airplay2: airplay2) } }
    func raopPreparing(client: String) {
        main { $0.preparing(client: client) }
    }
    func raopSessionStarted(client: String) { main { $0.sessionStarted(client: client) } }
    func raopSessionEnded() { main { $0.sessionEnded() } }
    func raopPCM(_ pcm: Data) { if let sender { sender.write(pcm) } else { stream.write(pcm) } }
    func raopFlush() {}
    func raopVolume(db: Float) { main { $0.airplayVolume(db: db) } }
    func raopMetadata(title: String?, artist: String?, album: String?) {
        main { $0.setMetadata(title: title, artist: artist, album: album) }
    }
    func raopArtwork(_ data: Data) { main { $0.setArtwork(data) } }
    func raopProgress(elapsed: Double, duration: Double?) { main { $0.setProgress(elapsed: elapsed, duration: duration) } }
    func raopPairingPIN(_ pin: String?) { if let pin { main { $0.append("Code d'appairage à saisir : \(pin)") } } }
    func raopPlaybackChanged(playing: Bool) { main { $0.playbackChanged(playing: playing) } }
    func raopLog(_ text: String) { main { $0.append(text) } }
    func raopRemote(_ remote: DACPRemote) { main { $0.setRemote(remote) } }
}
