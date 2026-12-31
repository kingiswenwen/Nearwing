import Foundation
import UniformTypeIdentifiers

/// Import is a preview. No password, host identity, access flags, recent
/// devices, or local display preferences belong in the exchange format.
enum ServerExchange {
    static let fileExtension = "lingju"
    static let prefix = "lingju-v1."
    static let contentType = UTType(exportedAs: "local.lingju.server-profile", conformingTo: .json)

    static func supports(_ url: URL) -> Bool {
        url.isFileURL && (url.host?.isEmpty != false || url.host?.lowercased() == "localhost")
            && [fileExtension, "json"].contains(url.pathExtension.lowercased())
    }

    static func read(_ url: URL) throws -> ServerProfile {
        guard supports(url) else { throw SettingsIssue.format }
        return try ServerProfile.preview(SettingsStore.read(url))
    }

    static func code(_ settings: ClientSettings) throws -> String {
        let raw = try settings.shareServer()
        return prefix
            + raw.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ source: String) throws -> ServerProfile {
        guard source.utf8.count <= 65536 else { throw SettingsIssue.format }
        let input = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if input.hasPrefix("{") { return try ServerProfile.preview(Data(input.utf8)) }
        guard input.hasPrefix(prefix) else { throw SettingsIssue.format }
        let encoded = input.dropFirst(prefix.count)
        guard !encoded.isEmpty,
            encoded.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            })
        else { throw SettingsIssue.format }
        var b64 = String(encoded).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: b64), data.base64EncodedString() == b64 else {
            throw SettingsIssue.format
        }
        return try ServerProfile.preview(data)
    }
}
