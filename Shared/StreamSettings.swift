import Foundation

enum StreamSettings {
    static let appGroupID = "group.com.local.screenmirror"
    static let defaults = UserDefaults(suiteName: appGroupID) ?? .standard

    enum Key {
        static let resolution = "resolution"
        static let fps = "fps"
        static let bitrate = "bitrate"
    }
}
