import Darwin
import Foundation
import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    private var encoder: H264Encoder?
    private var socketFD: Int32 = -1
    private var commandSource: DispatchSourceRead?
    private let socketLock = NSLock()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        do {
            try connectToApp()
            let defaults = StreamSettings.defaults
            let storedFPS = defaults.object(forKey: StreamSettings.Key.fps) == nil
                ? 30 : defaults.integer(forKey: StreamSettings.Key.fps)
            let storedBitrate = defaults.object(forKey: StreamSettings.Key.bitrate) == nil
                ? 4.0 : defaults.double(forKey: StreamSettings.Key.bitrate)
            let settings = H264Encoder.Settings(
                fps: min(max(storedFPS, 30), 60),
                bitrateMbps: min(max(storedBitrate, 2), 6)
            )
            encoder = H264Encoder(settings: settings) { [weak self] packet in
                self?.send(packet)
            }
        } catch {
            finishBroadcastWithError(error)
        }
    }

    override func broadcastPaused() {}

    override func broadcastResumed() {
        encoder?.requestKeyframe()
    }

    override func broadcastFinished() {
        commandSource?.cancel()
        commandSource = nil
        encoder = nil
        socketLock.lock()
        socketFD = -1
        socketLock.unlock()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                     with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        do {
            try encoder?.encode(sampleBuffer)
        } catch {
            finishBroadcastWithError(error)
        }
    }

    private func connectToApp() throws {
        guard let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: StreamSettings.appGroupID) else {
            throw NSError(domain: "ScreenMirror", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "App Group não configurado"])
        }
        let path = container.appendingPathComponent("sm.sock").path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw NSError(domain: "ScreenMirror", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Caminho do socket demasiado longo"])
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes) }

        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw posixError("socket") }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let error = posixError("connect")
            Darwin.close(descriptor)
            throw error
        }

        socketLock.lock()
        socketFD = descriptor
        socketLock.unlock()
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor,
                                                   queue: DispatchQueue(label: "sm.commands"))
        source.setEventHandler { [weak self] in
            var command: UInt8 = 0
            let count = Darwin.read(descriptor, &command, 1)
            if count == 1, command == 1 {
                self?.encoder?.requestKeyframe()
            }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
        commandSource = source
    }

    private func send(_ packet: Data) {
        socketLock.lock()
        defer { socketLock.unlock() }
        guard socketFD >= 0 else { return }
        packet.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(socketFD, base.advanced(by: sent),
                                        bytes.count - sent, 0)
                if count > 0 {
                    sent += count
                } else if errno != EINTR {
                    return
                }
            }
        }
    }

    private func posixError(_ operation: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "\(operation): \(String(cString: strerror(errno)))"])
    }
}
