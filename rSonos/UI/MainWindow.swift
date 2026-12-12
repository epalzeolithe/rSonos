import SwiftUI

/// Fenêtre principale : volet de la lecture en cours à gauche, groupes Sonos, réglages et journal à droite.
struct MainWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    /// Sections dépliables (repliées par défaut, état mémorisé).
    @AppStorage("settingsExpanded") private var settingsExpanded = false
    @AppStorage("logExpanded") private var logExpanded = false

    var body: some View {
        HStack(spacing: 0) {
            NowPlayingPane()
            Divider()
            form
        }
        .onChange(of: model.latencyAirPlay2) { _, _ in model.applyReceiverSettings() }
    }

    private var form: some View {
        @Bindable var model = model
        return Form {
            Section { header }

            Section("Groupes Sonos") {
                if model.groups.isEmpty {
                    Text(model.serviceOn ? (model.isScanning ? "Recherche des groupes…" : "Aucun groupe Sonos trouvé") : "Relais arrêtés")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(model.groups) { GroupRow(group: $0) }
                HStack {
                    Spacer()
                    Button { model.scan() } label: {
                        if model.isScanning { ProgressView().controlSize(.mini) } else { Label("Rechercher", systemImage: "arrow.clockwise") }
                    }
                    .buttonStyle(.borderless)
                    .disabled(!model.serviceOn)
                    .help("Rechercher les groupes Sonos")
                }
            }

            Section {
                DisclosureGroup(isExpanded: $settingsExpanded) {
                    Group {
                        Toggle(isOn: $model.autoStart) { settingLabel("Auto-démarrage", "bolt.fill", .orange) }
                        Toggle(isOn: $model.launchAtLogin) { settingLabel("Ouvrir à la connexion", "person.crop.circle.fill", .indigo) }
                        Toggle(isOn: $model.webEnabled) { settingLabel("Page web", "globe", .teal) }
                    }
                    .toggleStyle(.switch)
                    if model.webEnabled { webAddress }
                    LabeledContent {
                        Button("Ouvrir…") { openSettings() }
                    } label: {
                        settingLabel("Son, latence et noms", "slider.horizontal.3", .gray)
                    }
                } label: {
                    Label("Réglages", systemImage: "gearshape")
                }
            }

            Section {
                DisclosureGroup(isExpanded: $logExpanded) {
                    logContent
                } label: {
                    HStack {
                        Label("Journal", systemImage: "list.bullet.rectangle")
                        Spacer()
                        Button("Copier", systemImage: "doc.on.doc", action: copyLog)
                            .buttonStyle(.borderless)
                            .help("Copier le journal dans le presse-papiers")
                            .disabled(model.log.isEmpty)
                    }
                }
            } footer: {
                Text(BuildInfo.summary)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .controlSize(.small)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "airplayaudio")
                .font(.system(size: 20, weight: .semibold))
                .symbolEffect(.pulse, isActive: model.playingCount > 0)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(statusColor.gradient, in: .rect(cornerRadius: 12))
                .shadow(color: statusColor.opacity(0.35), radius: 6, y: 2)
            VStack(alignment: .leading, spacing: 3) {
                Text("rSonos").font(.system(.title3, design: .rounded, weight: .bold))
                StatusBadge(text: model.statusText, tint: statusColor)
            }
            Spacer()
            Button {
                model.serviceOn ? model.stop() : model.start()
            } label: {
                Label(model.serviceOn ? "Arrêter" : "Démarrer", systemImage: model.serviceOn ? "stop.fill" : "play.fill")
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.glassProminent)
            .tint(model.serviceOn ? .red : .accentColor)
            .controlSize(.regular)
            Button("Quitter", systemImage: "power") { NSApp.terminate(nil) }
                .buttonStyle(.glass)
                .controlSize(.regular)
                .help("Arrête les récepteurs et la lecture Sonos, puis quitte l’app")
        }
        .animation(.snappy, value: model.serviceOn)
    }

    private var webAddress: some View {
        LabeledContent {
            HStack(spacing: 6) {
                Text(model.webURL.absoluteString).textSelection(.enabled)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.webURL.absoluteString, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copier l'adresse")
                Link(destination: model.webURL) { Image(systemName: "safari") }
                    .help("Ouvrir dans le navigateur")
            }
        } label: {
            settingLabel("Adresse web", "link", .blue)
        }
    }

    /// Libellé de réglage avec pastille colorée, à la manière des Réglages Système.
    private func settingLabel(_ title: String, _ symbol: String, _ tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(tint.gradient, in: .rect(cornerRadius: 5))
            Text(title)
        }
    }

    private var logContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(model.log) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(entry.date, format: .dateTime.hour().minute().second())
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                        Text(entry.text)
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
                if model.log.isEmpty {
                    Text("Aucun événement").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .frame(height: 160)
    }

    private func copyLog() {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let text = model.log.reversed().map { "\(f.string(from: $0.date)) \($0.text)" }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private var statusColor: Color {
        if model.playingCount > 0 { return .blue }
        guard model.serviceOn else { return .secondary }
        if model.groups.contains(where: { if case .failed = $0.state { true } else { false } }) { return .red }
        if model.groups.contains(where: { $0.state == .starting }) { return .orange }
        return model.groups.isEmpty ? .orange : .green
    }
}

/// Pastille d'état colorée.
private struct StatusBadge: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(tint.opacity(0.14), in: .capsule)
            .lineLimit(1)
    }
}

/// Un groupe Sonos : état, mode, lecture en cours, volume et, en AirPlay 2, délai.
private struct GroupRow: View {
    @Environment(AppModel.self) private var model
    @Bindable var group: GroupRelay
    @State private var draggedVolume: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: group.streaming ? "hifispeaker.fill" : "hifispeaker")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(tint)
                    .symbolEffect(.pulse, isActive: group.streaming && !group.paused)
                    .frame(width: 32, height: 32)
                    .background(tint.opacity(0.14), in: .rect(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.name).font(.headline).lineLimit(1)
                    Text(group.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Picker("Mode", selection: $group.mode) {
                    ForEach(RelayMode.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .help(group.mode.explanation)
            }

            Group {
                HStack(spacing: 6) {
                    StatusBadge(text: group.statusText, tint: tint)
                    Text(group.receiverName).textSelection(.enabled)
                    if !group.sonosStatus.isEmpty { Text("·"); Text(group.sonosStatus) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

                if group.streaming, let title = group.title {
                    Label([title, group.artist].compactMap(\.self).joined(separator: " — "), systemImage: "music.note")
                        .font(.caption)
                        .lineLimit(1)
                }

                volumeRow
                if group.mode.usesAirPlay2 { delayRow }
            }
            .padding(.leading, 42)
        }
        .padding(.vertical, 4)
        .animation(.smooth, value: group.streaming)
    }

    private var volumeRow: some View {
        HStack(spacing: 8) {
            if group.streaming && group.canControl {
                GlassEffectContainer(spacing: 4) {
                    HStack(spacing: 4) {
                        Button { group.control(.previous) } label: { Image(systemName: "backward.fill") }
                            .help("Piste précédente")
                        Button { group.control(.playPause) } label: {
                            Image(systemName: group.paused ? "play.fill" : "pause.fill")
                                .contentTransition(.symbolEffect(.replace))
                        }
                        .help(group.paused ? "Lecture" : "Pause")
                        Button { group.control(.next) } label: { Image(systemName: "forward.fill") }
                            .help("Piste suivante")
                    }
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .padding(.trailing, 4)
            }
            Image(systemName: "speaker.fill").font(.caption).foregroundStyle(.secondary)
            Slider(value: Binding(get: { draggedVolume ?? Double(group.volume ?? 0) },
                                  set: { draggedVolume = $0; group.setVolume(Int($0.rounded())) }),
                   in: 0...100) { editing in
                if !editing { draggedVolume = nil }
            }
            .labelsHidden()
            .disabled(group.volume == nil)
            Image(systemName: "speaker.wave.3.fill").font(.caption).foregroundStyle(.secondary)
            Text(group.volume.map(String.init) ?? "–")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)
        }
    }

    /// Le délai est un réglage commun à tous les groupes en AirPlay 2 (voir Réglages → Son et latence).
    private var delayRow: some View {
        let delay = Binding<Double>(get: { model.latencyAirPlay2 }, set: { model.latencyAirPlay2 = ($0 * 10).rounded() / 10 })
        return HStack(spacing: 8) {
            Image(systemName: "timer").font(.caption).foregroundStyle(.secondary)
            Slider(value: delay, in: 0.1...3)
                .labelsHidden()
            Text(delay.wrappedValue.formatted(.number.precision(.fractionLength(1))) + " s")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)
        }
        .help("Délai AirPlay 2, commun aux groupes dans ce mode : plus court = moins de retard, mais le son peut sauter. Pris en compte à la prochaine lecture.")
    }

    private var tint: Color {
        if group.streaming { return group.paused ? .orange : .blue }
        switch group.state {
        case .stopped: return .secondary
        case .starting: return .orange
        case .running: return .green
        case .failed: return .red
        }
    }
}

/// Une fiche par groupe en lecture, sur fond de pochette floutée.
private struct NowPlayingPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let playing = model.groups.filter(\.streaming)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if playing.isEmpty {
                    card(nil)
                } else {
                    ForEach(playing) { card($0) }
                }
            }
            .padding(16)
        }
        .scrollIndicators(.never)
        .frame(width: 228)
        .frame(maxHeight: .infinity, alignment: .top)
        .background { ambientBackground(playing.first?.artwork) }
        .animation(.smooth, value: playing.map(\.id))
    }

    private func ambientBackground(_ artwork: Data?) -> some View {
        ZStack {
            Rectangle().fill(.background.secondary)
            if let artwork, let image = NSImage(data: artwork) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 60)
                    .opacity(0.55)
                    .transition(.opacity)
            }
        }
        .clipped()
    }

    private func card(_ group: GroupRelay?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Group {
                if let data = group?.artwork, let image = NSImage(data: data) {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: group != nil ? "music.note" : "airplayaudio")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.quaternary.opacity(0.5))
                }
            }
            .frame(width: 196, height: 196)
            .clipShape(.rect(cornerRadius: 18))
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.12)) }
            .shadow(color: .black.opacity(group?.artwork == nil ? 0 : 0.3), radius: 16, y: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(group != nil ? (group?.title ?? "Lecture en cours") : "Aucune lecture")
                    .font(.system(.headline, design: .rounded))
                    .lineLimit(2)
                if let group {
                    Text(group.name).font(.caption).foregroundStyle(.tint).lineLimit(1)
                    if let artist = group.artist { Text(artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                    if let album = group.album { Text(album).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
                    progress(group)
                } else {
                    Text("Diffusez depuis un appareil Apple")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func progress(_ group: GroupRelay) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let elapsed = group.elapsed(at: context.date) {
                VStack(spacing: 4) {
                    if let duration = group.duration, duration > 0 {
                        ProgressView(value: min(elapsed, duration), total: duration)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                    }
                    HStack {
                        Text(time(elapsed))
                        Spacer()
                        if let duration = group.duration { Text(time(duration)).foregroundStyle(.tertiary) }
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .padding(.top, 6)
            }
        }
    }

    private func time(_ t: Double) -> String {
        Duration.seconds(t).formatted(.time(pattern: .minuteSecond))
    }
}
