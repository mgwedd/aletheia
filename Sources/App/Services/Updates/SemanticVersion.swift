import Foundation

/// A minimal semantic version (major.minor.patch) for comparing the running
/// app against the latest published release. Pre-release/build metadata is
/// ignored — the update feed only ever advertises released versions.
struct SemanticVersion: Comparable, Equatable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Parses "1", "1.2", or "1.2.3" (missing components default to 0).
    /// Returns nil if the leading components aren't integers.
    init?(_ string: String) {
        let core = string.split(separator: "+").first.map(String.init) ?? string
        let base = core.split(separator: "-").first.map(String.init) ?? core
        let parts = base.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { return nil }

        func component(_ index: Int) -> Int? {
            guard index < parts.count else { return 0 }
            return Int(parts[index])
        }
        guard let major = component(0), let minor = component(1), let patch = component(2) else { return nil }
        self.init(major: major, minor: minor, patch: patch)
    }

    /// The macOS version this Mac runs.
    static var currentMacOS: SemanticVersion { macOS(reported: ProcessInfo.processInfo.operatingSystemVersion) }

    /// The version macOS reports, corrected for macOS 26: it can call itself 16
    /// to an app built with an earlier SDK. No macOS 16 was released.
    static func macOS(reported system: OperatingSystemVersion) -> SemanticVersion {
        let major = system.majorVersion == 16 ? 26 : system.majorVersion
        return SemanticVersion(major: major, minor: system.minorVersion, patch: system.patchVersion)
    }

    /// Without trailing zeros, as macOS versions are written: "15", "15.2".
    var shortDescription: String {
        if patch != 0 { return description }
        return minor == 0 ? "\(major)" : "\(major).\(minor)"
    }

    var description: String { "\(major).\(minor).\(patch)" }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}
