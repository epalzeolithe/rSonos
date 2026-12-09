import Foundation
import Observation
import ServiceManagement

/// État de l'application : découverte des groupes Sonos et un `GroupRelay` par groupe.
@Observable
final class AppModel {
    struct LogEntry: Identifiable { let id = UUID(); let date = Date(); let text: String }

    // MARK: Réglages persistés

    var autoStart: Bool { didSet { save(autoStart, "autoStart") } }
    var webEnabled: Bool { didSet { save(webEnabled, "webEnabled"); webEnabled ? startWeb() : web.stop() } }
    /// Ajouté au nom du groupe, pour le distinguer de l'enceinte Sonos elle-même dans le menu AirPlay.
    var nameSuffix: String { didSet { save(nameSuffix, "nameSuffix") } }
    /// Mode AirPlay 1 : audio envoyé d'avance à l'enceinte (s), ajouté à la latence.
    var prefill: Double { didSet { save(prefill, "prefill") } }
    /// Mode AirPlay 2 : délai entre l'envoi d'un échantillon et sa restitution (s).
    var latencyAirPlay2: Double { didSet { save(latencyAirPlay2, "latencyAirPlay2") } }
    var latencyHybrid: Double { didSet { save(latencyHybrid, "latencyHybrid") } }
    var refreshTitleOnSkip: Bool { didSet { save(refreshTitleOnSkip, "refreshTitleOnSkip") } }

    var launchAtLogin = SMAppService.mainApp.status == .enabled {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                append("Ouverture à la connexion : \(error.localizedDescription)")
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    // MARK: État

    private(set) var groups: [GroupRelay] = []
    private(set) var serviceOn = false
    private(set) var isScanning = false
    private(set) var log: [LogEntry] = []

    let webPort: UInt16
    @ObservationIgnored private let web = WebControlServer()
    @ObservationIgnored private var started = false
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    /// Redécouvertes consécutives où un groupe était absent (un raté réseau ne doit pas le retirer).
    @ObservationIgnored private var misses: [String: Int] = [:]
    /// Empêche macOS d'endormir l'app (App Nap) : l'audio doit partir à l'heure.
    @ObservationIgnored private var activity: NSObjectProtocol?

    var playingCount: Int { groups.filter(\.streaming).count }

    var statusText: String {
        guard serviceOn else { return "Relais arrêtés" }
        if groups.isEmpty { return isScanning ? "Recherche des groupes Sonos…" : "Aucun groupe Sonos trouvé" }
        if playingCount > 0 { return "Lecture sur \(playingCount) groupe\(playingCount > 1 ? "s" : "")" }
        return "\(groups.count) récepteur\(groups.count > 1 ? "s" : "") AirPlay prêt\(groups.count > 1 ? "s" : "")"
    }

    init() {
        let d = UserDefaults.standard
        autoStart = d.object(forKey: "autoStart") == nil ? true : d.bool(forKey: "autoStart")
        webEnabled = d.object(forKey: "webEnabled") == nil ? true : d.bool(forKey: "webEnabled")
        nameSuffix = d.string(forKey: "nameSuffix") ?? " (rSonos)"
        prefill = d.object(forKey: "prefill") == nil ? 0.4 : d.double(forKey: "prefill")
        latencyAirPlay2 = d.object(forKey: "latencyAirPlay2") == nil ? 2.0 : d.double(forKey: "latencyAirPlay2")
        latencyHybrid = d.object(forKey: "latencyHybrid") == nil ? 2.0 : d.double(forKey: "latencyHybrid")
        refreshTitleOnSkip = d.object(forKey: "refreshTitleOnSkip") == nil ? true : d.bool(forKey: "refreshTitleOnSkip")
        let p = d.integer(forKey: "webPort")
        webPort = p > 0 && p < 65536 ? UInt16(p) : 7580
    }

    func launch() {
        guard !started else { return }
        started = true
        append("rSonos \(BuildInfo.summary)")
        if webEnabled { startWeb() }
        if autoStart { start() }
    }

    func start() {
        guard !serviceOn else { return }
        serviceOn = true
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                         reason: "Relais AirPlay vers Sonos")
        groups.forEach { $0.start() }
        // Redécouverte régulière : groupes créés, dissous ou renommés depuis l'app Sonos.
        discoveryTask = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(groups.isEmpty ? 5 : 20))
            }
        }
    }

    func stop() {
        serviceOn = false
        discoveryTask?.cancel(); discoveryTask = nil
        groups.forEach { $0.stop() }
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        append("Relais arrêtés")
    }

    func stopForQuit() async {
        serviceOn = false
        discoveryTask?.cancel()
        for g in groups { await g.stopForQuit() }
    }

    /// Applique le suffixe de nom et les latences aux récepteurs déjà annoncés.
    func applyReceiverSettings() {
        for g in groups where g.isActive && !g.streaming { g.updateLead(); g.restartIfNeeded() }
    }

    func scan() { Task { await refresh() } }

    private func refresh() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        let found = await SonosClient.discover()
        if serviceOn { reconcile(found) }
    }

    private func reconcile(_ found: [SonosSpeaker]) {
        guard !found.isEmpty else { return } // découverte ratée : on garde l'existant
        var seen = Set<String>()
        for speaker in found {
            seen.insert(speaker.id)
            misses[speaker.id] = nil
            if let g = groups.first(where: { $0.id == speaker.id }) {
                g.update(from: speaker)
            } else {
                let g = GroupRelay(speaker: speaker, slot: allocateSlot(speaker.id), model: self)
                groups.append(g)
                append("Groupe Sonos « \(speaker.name) » (\(speaker.detail), \(speaker.ip))")
                if serviceOn { g.start() }
            }
        }
        for g in groups where !seen.contains(g.id) && !g.streaming {
            misses[g.id, default: 0] += 1
            if misses[g.id, default: 0] >= 2 {
                g.stop()
                groups.removeAll { $0 === g }
                misses[g.id] = nil
                append("Groupe Sonos « \(g.name) » disparu")
            }
        }
        groups.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Emplacement de ports du groupe, mémorisé pour garder les mêmes d'une exécution à l'autre.
    private func allocateSlot(_ id: String) -> Int {
        var map = UserDefaults.standard.dictionary(forKey: "groupSlots") as? [String: Int] ?? [:]
        let used = Set(groups.map(\.slot))
        if let s = map[id], !used.contains(s) { return s }
        var s = 0
        while used.contains(s) || map.values.contains(s) { s += 1 }
        map[id] = s
        UserDefaults.standard.set(map, forKey: "groupSlots")
        return s
    }

    func append(_ text: String) {
        NSLog("[rSonos] %@", text)
        log.insert(LogEntry(text: text), at: 0)
        if log.count > 200 { log.removeLast() }
    }

    private func save(_ v: Any, _ key: String) { UserDefaults.standard.set(v, forKey: key) }

    // MARK: - Page web

    var webURL: URL {
        var host = ProcessInfo.processInfo.hostName
        if !host.contains(".") { host += ".local" }
        return URL(string: "http://\(host):\(webPort)") ?? URL(string: "http://127.0.0.1:\(webPort)")!
    }

    private func startWeb() {
        web.log = { [weak self] t in Task { @MainActor in self?.append(t) } }
        web.handler = { [weak self] r in await self?.handleWeb(r) ?? .text("Indisponible", status: 503) }
        web.start(port: webPort)
    }

    /// N'accepte que les noms du réseau local : protège d'un site qui ferait pointer son nom vers le Mac.
    private func isLocalHost(_ header: String) -> Bool {
        var host = header.lowercased()
        if host.hasPrefix("[") { return true } // adresse IPv6 littérale
        if let colon = host.lastIndex(of: ":") { host = String(host[..<colon]) }
        return host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".local.") || !host.contains(".")
            || host.split(separator: ".").allSatisfy { Int($0) != nil }
    }

    private func handleWeb(_ r: WebControlServer.Request) -> WebControlServer.Response {
        guard isLocalHost(r.headers["host"] ?? "") else { return .text("Hôte refusé", status: 403) }
        switch (r.method, r.path) {
        case ("GET", "/"), ("HEAD", "/"):
            return .init(type: "text/html; charset=utf-8", body: Data(WebPage.html.utf8))
        case ("GET", "/api/status"), ("HEAD", "/api/status"):
            return .json(webStatus())
        case ("GET", "/api/artwork"):
            guard let a = groups.first(where: { $0.id == r.query["id"] })?.artwork else { return .text("Pas de pochette", status: 404) }
            return .init(type: a.starts(with: [0x89, 0x50]) ? "image/png" : "image/jpeg", body: a)
        case ("POST", "/api/command"):
            // Anti-CSRF : une page d'un autre site ne peut pas envoyer du JSON sans autorisation préalable (CORS).
            guard r.headers["content-type"]?.hasPrefix("application/json") == true else { return .text("JSON requis", status: 415) }
            if let origin = r.headers["origin"], let host = r.headers["host"],
               !origin.lowercased().hasSuffix("//" + host.lowercased()) {
                return .text("Origine refusée", status: 403)
            }
            guard let c = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any], let action = c["action"] as? String else {
                return .text("Commande invalide", status: 400)
            }
            return runCommand(action, c) ? .json(["ok": true]) : .text("Commande refusée", status: 400)
        default:
            return .text("Introuvable", status: 404)
        }
    }

    private func runCommand(_ action: String, _ c: [String: Any]) -> Bool {
        let group = groups.first { $0.id == c["id"] as? String }
        switch action {
        case "start": start()
        case "stop": stop()
        case "scan": scan()
        case "mode":
            guard let group, let mode = (c["value"] as? String).flatMap(RelayMode.init) else { return false }
            group.mode = mode
        case "control":
            let commands: [String: DACPRemote.Command] = ["playpause": .playPause, "next": .next, "previous": .previous]
            guard let group, group.canControl, let v = c["value"] as? String, let command = commands[v] else { return false }
            group.control(command)
        case "volume":
            guard let group, let v = c["value"] as? Int else { return false }
            group.setVolume(v)
        default: return false
        }
        return true
    }

    private func webStatus() -> [String: Any] {
        let now = Date()
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let list: [[String: Any]] = groups.map { g in
            var d: [String: Any] = [
                "id": g.id, "name": g.name, "receiverName": g.receiverName, "detail": g.detail, "mode": g.mode.rawValue,
                "failed": { if case .failed = g.state { true } else { false } }(), "status": g.statusText,
                "streaming": g.streaming, "paused": g.paused, "sonosStatus": g.sonosStatus, "canControl": g.canControl,
            ]
            if let v = g.volume { d["volume"] = v }
            if let v = g.streamDiagnostics { d["diagnostics"] = v }
            if g.streaming {
                if let v = g.title { d["title"] = v }
                if let v = g.artist { d["artist"] = v }
                if let v = g.album { d["album"] = v }
                if let v = g.elapsed(at: now) { d["elapsed"] = v }
                if let v = g.duration { d["duration"] = v }
                if let v = g.artwork { d["artwork"] = v.count }
            }
            return d
        }
        return ["status": statusText, "active": serviceOn, "scanning": isScanning, "groups": list, "build": BuildInfo.summary,
                "log": log.prefix(60).map { ["time": f.string(from: $0.date), "text": $0.text] }]
    }
}
