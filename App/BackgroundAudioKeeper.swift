import AVFoundation
import os

@MainActor
final class BackgroundAudioKeeper {
    private let log = Logger(subsystem: "com.local.screenmirror", category: "audio")
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var watchdog: Task<Void, Never>?
    private var observers: [Task<Void, Never>] = []

    func start() {
        stop()
        ensurePlaying()

        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                self?.ensurePlaying()
            }
        }
        observe(AVAudioSession.interruptionNotification, rebuild: false)
        observe(AVAudioSession.mediaServicesWereResetNotification, rebuild: true)
    }

    func stop() {
        watchdog?.cancel()
        watchdog = nil
        observers.forEach { $0.cancel() }
        observers = []
        guard engine != nil else { return }
        tearDown()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func resumeIfNeeded() {
        if watchdog != nil { ensurePlaying() }
    }

    private func observe(_ name: Notification.Name, rebuild: Bool) {
        observers.append(Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: name).map({ _ in () }) {
                if rebuild { self?.tearDown() }
                self?.ensurePlaying()
            }
        })
    }

    private func tearDown() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
    }

    private func ensurePlaying() {
        if engine?.isRunning == true && player?.isPlaying == true { return }
        tearDown()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100),
                  let samples = buffer.floatChannelData else { return }
            buffer.frameLength = buffer.frameCapacity
            samples[0].initialize(repeating: 0, count: Int(buffer.frameLength))

            let newEngine = AVAudioEngine()
            let newPlayer = AVAudioPlayerNode()
            newEngine.attach(newPlayer)
            newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: format)
            try newEngine.start()
            newPlayer.scheduleBuffer(buffer, at: nil, options: .loops)
            newPlayer.play()
            engine = newEngine
            player = newPlayer
        } catch {
            log.error("Áudio de fundo falhou: \(error.localizedDescription)")
        }
    }
}
