import Foundation
import Network

// MARK: - Télécommande DACP

/// Pilotage de l'émetteur (lecture/pause, suivant, précédent) : il annonce `_dacp._tcp` sous le nom
/// « iTunes_Ctrl_<DACP-ID> » et n'accepte que les requêtes portant son en-tête Active-Remote.
nonisolated final class DACPRemote: Sendable {
    enum Command: String, Sendable { case playPause = "playpause", next = "nextitem", previous = "previtem", pause = "pause" }

    let dacpID: String
    let activeRemote: String
    var key: String { dacpID + "/" + activeRemote }
    private static let queue = DispatchQueue(label: "dacp.remote")

    init?(headers: [String: String]) {
        guard let id = headers["dacp-id"], let ar = headers["active-remote"], !id.isEmpty, !ar.isEmpty else { return nil }
        dacpID = id; activeRemote = ar
    }

    func send(_ command: Command, log: @escaping @Sendable (String) -> Void) {
        let endpoint = NWEndpoint.service(name: "iTunes_Ctrl_\(dacpID)", type: "_dacp._tcp", domain: "local.", interface: nil)
        let c = NWConnection(to: endpoint, using: .tcp)
        let req = "GET /ctrl-int/1/\(command.rawValue) HTTP/1.1\r\nHost: iTunes_Ctrl_\(dacpID)\r\nActive-Remote: \(activeRemote)\r\nConnection: close\r\n\r\n"
        c.stateUpdateHandler = { st in
            switch st {
            case .ready:
                c.send(content: Data(req.utf8), completion: .contentProcessed { _ in
                    c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                        let line = data.flatMap { String(decoding: $0, as: UTF8.self).components(separatedBy: "\r\n").first } ?? "pas de réponse"
                        log("Télécommande \(command.rawValue) : \(line)")
                        c.cancel()
                    }
                })
            case .failed(let e), .waiting(let e):
                log("Télécommande \(command.rawValue) : \(e.localizedDescription)")
                c.cancel()
            default: break
            }
        }
        c.start(queue: Self.queue)
        Self.queue.asyncAfter(deadline: .now() + 5) { c.cancel() }
    }
}
