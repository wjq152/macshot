import Foundation

enum BuildVariant {
    #if OFFLINE
    static let isOffline = true
    private static let upstreamDisplayName = "macshot Offline"
    #else
    static let isOffline = false
    private static let upstreamDisplayName = "macshot"
    #endif

    /// Personal NicShot build, selected purely by bundle identifier so the
    /// upstream macshot build keeps its original branding.
    static var isNicShotPersonalBuild: Bool {
        Bundle.main.bundleIdentifier == "com.wjq152.nicshot"
    }

    static var displayName: String {
        isNicShotPersonalBuild ? "NicShot" : upstreamDisplayName
    }

    /// Always read the bundle version so later releases show their real
    /// version without a code change here.
    static var shortVersionString: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    static var repositoryURL: URL {
        if isNicShotPersonalBuild {
            return URL(string: "https://github.com/wjq152/macshot")!
        }
        return URL(string: "https://github.com/sw33tLie/macshot")!
    }

    static var repositoryDisplayName: String {
        isNicShotPersonalBuild ? "github.com/wjq152/macshot" : "github.com/sw33tLie/macshot"
    }
}
