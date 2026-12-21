import ReplayKit
import SwiftUI
import UIKit

struct ContentView: View {
    let model: MirrorModel

    @AppStorage(StreamSettings.Key.resolution, store: StreamSettings.defaults)
    private var resolution = 720
    @AppStorage(StreamSettings.Key.fps, store: StreamSettings.defaults)
    private var fps = 30
    @AppStorage(StreamSettings.Key.bitrate, store: StreamSettings.defaults)
    private var bitrate = 4.0

    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                addressSection
                statusSection
                broadcastSection
                qualitySection
            }
            .navigationTitle("ScreenMirror")
        }
        .preferredColorScheme(.dark)
    }

    private var addressSection: some View {
        Section("Abrir no browser") {
            if let url = model.ip.pageURL {
                Text(url)
                    .font(.title3.monospaced())
                    .textSelection(.enabled)
                Button(copied ? "Endereço copiado" : "Copiar endereço",
                       systemImage: copied ? "checkmark" : "doc.on.doc") {
                    UIPasteboard.general.string = url
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                }
            } else {
                Text("Liga o Hotspot Pessoal ou uma rede Wi-Fi.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var statusSection: some View {
        Section("Estado") {
            Toggle("Servidor", isOn: Binding(
                get: { model.isServerOn },
                set: { model.setServer($0) }))
            Label {
                Text(stateText)
            } icon: {
                Image(systemName: "circle.fill").foregroundStyle(stateColor)
            }
            LabeledContent("Clientes ligados", value: "\(model.status.viewers)")
            if let error = model.status.lastError {
                Text(error).foregroundStyle(.red)
            }
        }
    }

    private var stateText: String {
        if !model.status.isRunning { return "Servidor parado" }
        return model.status.broadcasting ? "A transmitir" : "À espera da transmissão"
    }

    private var stateColor: Color {
        if !model.status.isRunning { return .gray }
        return model.status.broadcasting ? .green : .orange
    }

    private var broadcastSection: some View {
        Section {
            HStack(spacing: 16) {
                BroadcastPicker().frame(width: 60, height: 60)
                Text("Toca no ícone para iniciar ou parar a transmissão.")
            }
        } header: {
            Text("Transmissão")
        } footer: {
            Text("Mantém o ecrã desbloqueado. Ao bloquear, o iOS termina a captura.")
        }
    }

    private var qualitySection: some View {
        Section {
            Picker("Resolução", selection: $resolution) {
                Text("720p").tag(720)
                Text("1080p").tag(1080)
            }
            Picker("Imagens por segundo", selection: $fps) {
                Text("30").tag(30)
                Text("60").tag(60)
            }
            VStack(alignment: .leading) {
                Text("Bitrate: \(bitrate, format: .number.precision(.fractionLength(1))) Mbps")
                Slider(value: $bitrate, in: 2...6, step: 0.5)
            }
        } header: {
            Text("Qualidade")
        } footer: {
            Text("Aplica-se na próxima transmissão.")
        }
        .disabled(model.status.broadcasting)
    }
}

private struct BroadcastPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        picker.preferredExtension = (Bundle.main.bundleIdentifier ?? "") + ".BroadcastExtension"
        picker.showsMicrophoneButton = false
        for case let button as UIButton in picker.subviews {
            button.imageView?.tintColor = .white
        }
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
