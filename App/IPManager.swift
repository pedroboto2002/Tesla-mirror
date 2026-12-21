import Darwin
import Foundation
import Observation

struct LocalAddress: Equatable {
    let interface: String
    let ip: String
    var isHotspot: Bool { interface.hasPrefix("bridge") || interface.hasPrefix("ap") }
}

@MainActor @Observable
final class IPManager {
    private(set) var address: LocalAddress?
    private var task: Task<Void, Never>?

    var pageURL: String? {
        address.map { "http://\($0.ip):\(LocalWebServer.httpPort)" }
    }

    func start() {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    func refresh() {
        let current = Self.currentAddress()
        if current != address { address = current }
    }

    nonisolated static func currentAddress() -> LocalAddress? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }

        func rank(_ name: String) -> Int? {
            if name.hasPrefix("bridge") { return 0 }
            if name.hasPrefix("ap") { return 1 }
            if name == "en0" { return 2 }
            return nil
        }

        var best: (rank: Int, address: LocalAddress)?
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(pointer.pointee.ifa_flags)
            guard flags & (IFF_UP | IFF_RUNNING) == (IFF_UP | IFF_RUNNING),
                  flags & IFF_LOOPBACK == 0,
                  let socketAddress = pointer.pointee.ifa_addr,
                  socketAddress.pointee.sa_family == UInt8(AF_INET) else { continue }

            let name = String(cString: pointer.pointee.ifa_name)
            guard let priority = rank(name), priority < (best?.rank ?? Int.max) else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(socketAddress, socklen_t(socketAddress.pointee.sa_len),
                              &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            best = (priority, LocalAddress(interface: name, ip: String(cString: host)))
        }
        return best?.address
    }
}
