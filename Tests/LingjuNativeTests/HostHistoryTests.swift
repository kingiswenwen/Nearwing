import Foundation
import Testing

@testable import LingjuNative

struct HostHistoryTests {
    @Test func finiteEventVocabularyAndLevelsNeverRecordRawErrors() {
        var log = HostHistory()
        log.configure(.warning)
        log.record(.registered)
        log.record(.offer)
        log.record(.offline)
        let secret = "hidden-user@example.test/Private Documents/credentials"
        log.failure(NSError(domain: secret, code: 123, userInfo: [NSLocalizedDescriptionKey: secret]))
        #expect(log.entries.map(\.event) == [.offline, .stoppedUnexpectedly])
        #expect(!log.summary.contains(secret))
        log.configure(.error)
        #expect(log.entries.map(\.event) == [.stoppedUnexpectedly])
        log.configure(.info)
        log.record(.offer)
        log.record(.registered)
        #expect(log.entries.map(\.event) == [.stoppedUnexpectedly, .registered])
        log.configure(.debug)
        log.record(.offer)
        #expect(log.entries.last?.event == .offer)
        log.clear()
        #expect(log.entries.isEmpty)
    }
    @Test func eventHistoryHasABoundAndCombinesRepeatedWarnings() {
        var log = HostHistory()
        log.configure(.debug)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<1000 { log.record(.offline, at: date.addingTimeInterval(Double(i))) }
        #expect(log.entries.count == 1 && log.entries.first?.count == 1000)
        #expect(log.summary.contains("1000"))
        for i in 1...201 {
            log.record(i % 2 == 0 ? .offline : .registered, at: date.addingTimeInterval(Double(i + 999)))
        }
        #expect(log.entries.count == 48)
        #expect(log.entries.last?.event == .registered)
        #expect(log.entries.first?.event == .offline)
    }
}
