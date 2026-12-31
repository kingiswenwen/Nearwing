import Foundation

/// The update feed belongs to the software publisher. A server profile, a
/// remote peer and a bookmark cannot select a feed or change its signing key.
struct UpdatePolicy: Equatable {
    let configured: Bool
    let enabled: Bool

    var automatic: Bool { configured && enabled }

    func permitsCheck(manual: Bool) -> Bool {
        // An explicit menu command is independent of unattended network access.
        manual || automatic
    }

    static func permitsArchive(installedBuild: String, offeredBuild: String, signatureValid: Bool,
                               application: Bool, url: URL?) -> Bool {
        guard signatureValid, application,
              let current = UInt64(installedBuild), let next = UInt64(offeredBuild), next > current,
              String(next) == offeredBuild, let url,
              url.user == nil, url.password == nil, url.host != nil else { return false }
        #if NEARWING_UPDATE_SMOKE
        guard url.scheme == "http", url.host == "127.0.0.1" else { return false }
        #else
        guard url.scheme == "https" else { return false }
        #endif
        return url.pathExtension.lowercased() == "zip"
    }
}
