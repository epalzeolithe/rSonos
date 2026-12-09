import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Général", systemImage: "gearshape") { GeneralSettings() }
            Tab("Son et latence", systemImage: "waveform") { AudioSettings() }
            Tab("Journal", systemImage: "list.bullet.rectangle") { LogView() }
        }
        .frame(width: 560, height: 440)
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @State private var suffix = ""

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Ouvrir à la connexion", isOn: $model.launchAtLogin)
                Toggle("Démarrer les relais à l'ouverture", isOn: $model.autoStart)
            }
            Section {
                TextField("Suffixe des récepteurs", text: $suffix)
                    .onSubmit(applySuffix)
                Button("Appliquer", action: applySuffix).disabled(suffix == model.nameSuffix)
            } footer: {
                Text("Vos enceintes Sonos apparaissent déjà sous leur propre nom dans le menu AirPlay : le suffixe distingue les récepteurs rSonos.")
            }
            Section {
                Toggle("Page web de contrôle sur le réseau local", isOn: $model.webEnabled)
                if model.webEnabled {
                    Link(model.webURL.absoluteString, destination: model.webURL)
                }
            } footer: {
                Text("Sans mot de passe : toute personne connectée à votre réseau peut l'utiliser.")
            }
            Section {
                LabeledContent("Version", value: BuildInfo.summary)
                if let date = BuildInfo.date {
                    LabeledContent("Compilée le", value: date.formatted(date: .long, time: .shortened))
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { suffix = model.nameSuffix }
    }

    private func applySuffix() {
        model.nameSuffix = suffix
        model.applyReceiverSettings()
    }
}

private struct AudioSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                slider("Réserve anti-coupures", value: $model.prefill, in: 0...2)
                Toggle("Actualiser le titre sur les Sonos quand on change de piste", isOn: $model.refreshTitleOnSkip)
            } header: {
                Text("Mode AirPlay 1")
            } footer: {
                Text("Moins de réserve : moins de latence, mais des coupures si le Wi-Fi hésite. L'actualisation du titre ajoute une brève coupure au changement de piste.")
            }
            Section {
                slider("Latence en mode AirPlay 2", value: $model.latencyAirPlay2, in: 0.1...3)
                slider("Latence en mode Hybride", value: $model.latencyHybrid, in: 0.5...3)
            } header: {
                Text("Envoi AirPlay 2")
            } footer: {
                Text("Appliquée à la prochaine lecture. 2 s est la valeur sûre ; descendez par paliers tant que le son reste net. Sous 0,5 s : expérimental, le début des morceaux peut manquer ou rien ne sortir.")
            }
            Section("Volume maximal (curseur de l'iPhone au maximum)") {
                ForEach(model.groups) { group in
                    slider(group.name, value: Binding(get: { Double(group.maxVolume) }, set: { group.maxVolume = Int($0) }),
                           in: 10...100, step: 5, unit: "")
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.latencyAirPlay2) { _, _ in model.applyReceiverSettings() }
    }

    private func slider(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>,
                        step: Double = 0.1, unit: String = " s") -> some View {
        LabeledContent(title) {
            HStack {
                Slider(value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = ($0 / step).rounded() * step }),
                       in: range)
                    .frame(width: 180)
                Text(value.wrappedValue.formatted(.number.precision(.fractionLength(step < 1 ? 1 : 0))) + unit)
                    .monospacedDigit()
                    .frame(width: 46, alignment: .trailing)
            }
        }
    }
}

private struct LogView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                VStack(alignment: .leading) {
                    ForEach(model.groups) { group in
                        if let diagnostics = group.streamDiagnostics {
                            Text("\(group.name) : \(diagnostics)").font(.caption.monospacedDigit())
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top], 10)
            }
            .fixedSize(horizontal: false, vertical: true)
            List(model.log) { entry in
                HStack(alignment: .firstTextBaseline) {
                    Text(entry.date, format: .dateTime.hour().minute().second())
                        .foregroundStyle(.secondary)
                    Text(entry.text).textSelection(.enabled)
                }
                .font(.system(.caption, design: .monospaced))
            }
            Button("Copier le journal") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.log.reversed().map { "\($0.date.formatted(date: .omitted, time: .standard)) \($0.text)" }
                    .joined(separator: "\n"), forType: .string)
            }
            .padding(8)
        }
    }
}
