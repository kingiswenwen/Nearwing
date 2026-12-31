import Foundation
import Testing
@testable import LingjuNative

struct UpdatePolicyTests {
    @Test func automaticChecksRequireOptInAndAConfiguredProfile() {
        for configured in [false, true] {
            for enabled in [false, true] {
                let policy = UpdatePolicy(configured: configured, enabled: enabled)
                #expect(policy.automatic == (configured && enabled))
                #expect(policy.permitsCheck(manual: false) == (configured && enabled))
                #expect(policy.permitsCheck(manual: true))
            }
        }
    }

    @Test func onlyASignedNewerApplicationArchiveIsEligible() {
        let zip = URL(string: "https://downloads.example.test/version.zip")
        func allowed(_ version: String, signature: Bool = true, app: Bool = true, url: URL? = zip) -> Bool {
            UpdatePolicy.permitsArchive(installedBuild: "68", offeredBuild: version, signatureValid: signature,
                                        application: app, url: url)
        }
        #expect(allowed("69"))
        #expect(allowed("100"))
        for stale in ["", "0", "67", "68", "069", "69.0", "-1", "+70", "18446744073709551616"] {
            #expect(!allowed(stale))
        }
        #expect(!allowed("69", signature: false))
        #expect(!allowed("69", app: false))
        #expect(!allowed("69", url: nil))
        for url in ["http://downloads.example.test/app.zip", "https://downloads.example.test/change.pkg",
                    "file:///tmp/library.zip", "https://user@downloads.example.test/app.zip"] {
            #expect(!allowed("69", url: URL(string: url)))
        }
    }
}
