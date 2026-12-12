import Foundation

/// The system marketing version is numeric. The signed release identifier also
/// records the prerelease, which must remain visible in the client UI.
public enum SkyBridgeClientRelease {
    public static func displayName(in bundle: Bundle = .main) -> String {
        displayName(
            version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            release: bundle.object(forInfoDictionaryKey: "SkyBridgeReleaseVersion") as? String
        )
    }

    public static func displayName(version: String?, release: String?) -> String {
        guard let version, !version.isEmpty else { return "—" }
        guard let release, !release.isEmpty, release != version else { return version }
        let prefix = version + "-beta."
        guard release.hasPrefix(prefix) else { return release }
        let number = release.dropFirst(prefix.count)
        guard let value = Int(number), value > 0, String(value) == number else { return release }
        return "\(version) Beta \(value)"
    }
}
