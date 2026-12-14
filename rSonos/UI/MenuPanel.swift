import SwiftUI

/// Panneau de l'icône de la barre des menus.
struct MenuPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openURL) private var openURL
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 12) {
            header
            if model.groups.isEmpty {
                ContentUnavailableView {
                    Label(model.serviceOn ? "Aucun groupe Sonos" : "Relais arrêtés", systemImage: "hifispeaker.slash")
                } description: {
                    Text(model.serviceOn
                         ? "Vérifiez que les enceintes sont sur le même réseau et que l'accès au réseau local est autorisé."
                         : "Activez les relais pour voir vos groupes dans le menu AirPlay.")
                }
                .frame(height: 180)
            } else {
                // Au-delà de trois groupes, la liste défile.
                if model.groups.count > 3 {
                    ScrollView { cards }.frame(height: 520)
                } else {
                    cards
                }
            }
            footer
        }
        .padding(14)
        .frame(width: 380)
    }

    private var cards: some View {
        VStack(spacing: 10) {
            ForEach(model.groups) { GroupCard(group: $0) }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "airplayaudio")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("rSonos").font(.headline)
                    Text("build \(BuildInfo.build)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(model.statusText).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Relais", isOn: Binding(get: { model.serviceOn }, set: { $0 ? model.start() : model.stop() }))
                .toggleStyle(.switch)
                .labelsHidden()
                .help("Activer ou arrêter les récepteurs AirPlay")
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            if model.webEnabled {
                Button("Page web", systemImage: "globe") { openURL(model.webURL) }
                    .help(model.webURL.absoluteString)
            }
            Button("Fenêtre", systemImage: "macwindow") { DockIcon.showMainWindow(openWindow) }
            Button("Réglages", systemImage: "gearshape") {
                NSApp.activate()
                openSettings()
            }
            Spacer()
            Button("Quitter", systemImage: "power") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .buttonStyle(.borderless)
        .font(.callout)
    }
}

private struct GroupCard: View {
    @Environment(AppModel.self) private var model
    @Bindable var group: GroupRelay
    @State private var draggedVolume: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.name).font(.headline)
                    Text(group.detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Circle().fill(color).frame(width: 9, height: 9).padding(.top, 5)
            }

            if group.streaming { nowPlaying }

            HStack(spacing: 8) {
                Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                Slider(value: Binding(get: { draggedVolume ?? Double(group.volume ?? 0) },
                                      set: { draggedVolume = $0; group.setVolume(Int($0.rounded())) }),
                       in: 0...100) { editing in
                    if !editing { draggedVolume = nil }
                }
                .disabled(group.volume == nil)
                Text(group.volume.map(String.init) ?? "–")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 26, alignment: .trailing)
            }

            Picker("Mode", selection: $group.mode) {
                ForEach(RelayMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help(group.mode.explanation)

            VStack(alignment: .leading, spacing: 2) {
                Text(group.statusText)
                if !group.sonosStatus.isEmpty { Text(group.sonosStatus) }
                if !group.streaming { Text("« \(group.receiverName) » · \(group.mode.explanation)") }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
    }

    private var color: Color {
        if group.streaming { return group.paused ? .orange : .accentColor }
        if case .failed = group.state { return .red }
        return group.state == .running ? .green : .gray
    }

    private var nowPlaying: some View {
        HStack(spacing: 10) {
            Group {
                if let data = group.artwork, let image = NSImage(data: data) {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "music.note").font(.title2).foregroundStyle(.secondary)
                }
            }
            .frame(width: 56, height: 56)
            .background(.quaternary)
            .clipShape(.rect(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 3) {
                Text(group.title ?? "Lecture en cours").lineLimit(1)
                if let artist = group.artist {
                    Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                progress
            }
            Spacer(minLength: 0)
            if group.canControl {
                HStack(spacing: 4) {
                    Button("Précédent", systemImage: "backward.fill") { group.control(.previous) }
                    Button("Lecture ou pause", systemImage: group.paused ? "play.fill" : "pause.fill") { group.control(.playPause) }
                    Button("Suivant", systemImage: "forward.fill") { group.control(.next) }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
        }
    }

    private var progress: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let elapsed = group.elapsed(at: context.date), let duration = group.duration, duration > 0 {
                HStack(spacing: 6) {
                    ProgressView(value: min(elapsed, duration), total: duration)
                    Text("\(time(elapsed)) / \(time(duration))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
        }
    }

    private func time(_ t: Double) -> String {
        Duration.seconds(t).formatted(.time(pattern: .minuteSecond))
    }
}
