import Observation
import SwiftUI

@MainActor @Observable
final class MirrorModel {
    let ip = IPManager()
    private(set) var status = LocalWebServer.Status()
    private(set) var isServerOn = false

    private let server = LocalWebServer()
    private let audio = BackgroundAudioKeeper()

    init() {
        server.onStatusChange = { [weak self] status in
            MainActor.assumeIsolated { self?.apply(status) }
        }
    }

    func setServer(_ on: Bool) {
        isServerOn = on
        if on {
            audio.start()
            server.start()
        } else {
            server.stop()
            audio.stop()
        }
    }

    func sceneChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            ip.start()
            if isServerOn {
                audio.resumeIfNeeded()
                server.start()
            }
        case .background:
            ip.stop()
        default:
            break
        }
    }

    private func apply(_ new: LocalWebServer.Status) {
        status = new
        if new.lastError != nil && !new.isRunning {
            isServerOn = false
            audio.stop()
        }
    }
}

@main
struct MirrorApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = MirrorModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .task { model.setServer(true) }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            model.sceneChanged(phase)
        }
    }
}
