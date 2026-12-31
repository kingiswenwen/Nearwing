import CLingju
import Testing
@testable import LingjuNative

@MainActor
struct NativeSessionTests {
    @Test func cancelTwiceBeforeFirstFrame() throws {
        let session = try NativeSession()
        let token = session.handle
        #expect(session.stage == .connecting)
        session.close()
        session.close()
        #expect(session.stage == .closed)
        #expect(!lj_fixture_frame(token, 1))
        #expect(!session.readFrame { _, _, _, _ in Issue.record("closed window updated") })
        #expect(throws: NativeSession.Failure.closed) { try session.retry() }
    }

    @Test func retryDiscardsTheOldWindowEvents() throws {
        let session = try NativeSession()
        let old = session.handle
        #expect(lj_fixture_frame(old, 20))
        try session.retry()
        #expect(old != session.handle)
        #expect(!lj_fixture_frame(old, 30))
        lj_session_close(old)
        #expect(session.stage == .connecting)
        #expect(!session.readFrame { _, _, _, _ in Issue.record("stale generation") })
        #expect(lj_fixture_frame(session.handle, 40))
        #expect(lj_fixture_frame(session.handle, 50))
        #expect(session.stage == .connected)
        var seen: [UInt8] = []
        let received = session.readFrame { width, height, stride, pixels in
            #expect(width == 2 && height == 1 && stride == 8)
            seen = Array(pixels)
        }
        #expect(received)
        #expect(seen == [50, 0, 0, 255, 0, 0, 50, 255])
        #expect(!session.readFrame { _, _, _, _ in Issue.record("duplicate delivery") })
    }

    @Test func closeFromInsideFrameConsumer() throws {
        let session = try NativeSession()
        #expect(lj_fixture_frame(session.handle, 70))
        let received = session.readFrame { _, _, _, pixels in
            session.close()
            #expect(pixels.first == 70)
            #expect(pixels.last == 255)
        }
        #expect(received)
        #expect(session.stage == .closed)
    }

    @Test func deinitReleasesSessionEvenWithQueuedWork() async throws {
        var session: NativeSession? = try NativeSession()
        let token = try #require(session?.handle)
        let released = { [weak session] in session == nil }
        let lateFrame = Task { @MainActor in lj_fixture_frame(token, 88) }
        session = nil
        #expect(released())
        #expect(await lateFrame.value == false)
        #expect(lj_session_stage(token) == 0)
        let replacement = try NativeSession()
        #expect(token != replacement.handle)
        #expect(replacement.stage == .connecting)
    }

    @Test func reentrantConsumerWaitsUntilTheCurrentFrameIsReleased() throws {
        let session = try NativeSession()
        #expect(lj_fixture_frame(session.handle, 5))
        let delivered = session.readFrame { _, _, _, first in
            #expect(lj_fixture_frame(session.handle, 10))
            #expect(!session.readFrame { _, _, _, _ in Issue.record("overlapping leases") })
            #expect(first.first == 5)
        }
        #expect(delivered)
        var marker: UInt8?
        let received = session.readFrame { _, _, _, last in marker = last.first }
        #expect(received)
        #expect(marker == 10)
    }

    @Test func invalidHandlesAreSafe() {
        for handle: UInt64 in [0, .max] {
            lj_session_close(handle)
            #expect(lj_session_stage(handle) == 0)
            #expect(lj_session_retry(handle) == 0)
            #expect(!lj_session_read(handle, nil, nil))
        }
    }
}
