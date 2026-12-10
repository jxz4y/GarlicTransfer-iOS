import Foundation
import XCTest
@testable import GarlicCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class UploadStallRegressionTests:XCTestCase {
    private enum FixtureError:Error,Equatable {case idle, socket}

    // A local connected socket pair stays open without sending bytes. This
    // exercises the production deadline and cancellation primitives, not the
    // iOS-only authenticated upload protocol or its socket adapter.
    private func connectedSockets()throws->(Int32,Int32) {
        var fds=[Int32](repeating:-1,count:2)
        #if canImport(Darwin)
        let kind=SOCK_STREAM
        #else
        let kind=Int32(SOCK_STREAM.rawValue)
        #endif
        guard socketpair(AF_UNIX,kind,0,&fds)==0 else{throw FixtureError.socket}
        return (fds[0],fds[1])
    }

    private static func waitForInput(_ fd:Int32,timer:TransferProgressDeadline)throws {
        while ProcessInfo.processInfo.systemUptime<timer.cutoff {
            try BlockingIO.checkCancellation()
            var descriptor=pollfd(fd:fd,events:Int16(POLLIN),revents:0)
            let result=poll(&descriptor,1,10)
            if result>0 {throw FixtureError.socket} // Silent peer must stay connected and unreadable.
            if result<0 && errno != EINTR {throw FixtureError.socket}
        }
        throw FixtureError.idle
    }

    func testSilentConnectedSocketReachesIdleCutoffWithoutEOF()async throws {
        let (reader,peer)=try connectedSockets()
        defer{_ = close(reader);_ = close(peer)}
        do {
            try await BlockingIO.run {
                let timer=TransferProgressDeadline(now:ProcessInfo.processInfo.systemUptime,remaining:3,idle:0.1)
                try Self.waitForInput(reader,timer:timer)
            }
            XCTFail("A silent peer must not count as progress")
        } catch let error as FixtureError {XCTAssertEqual(error,.idle)}
    }

    func testContinuousProgressCanCrossOldUploadDeadlineWithIdleProtection() {
        let start:TimeInterval=500
        let oldLimit:TimeInterval=900+3600
        // Model the proposed removal without changing production upload policy.
        var timer=TransferProgressDeadline(now:start,remaining:Date.distantFuture.timeIntervalSinceNow,idle:60)
        for elapsed in stride(from:30,through:7200,by:30) {
            let now=start+Double(elapsed)
            XCTAssertLessThan(now,timer.cutoff)
            timer.progressed(at:now)
            XCTAssertEqual(timer.cutoff,now+60)
        }
        XCTAssertGreaterThan(timer.cutoff,start+oldLimit)
        XCTAssertEqual(timer.cutoff,start+7200+60)
    }

    func testCancellationUnwindsSilentSocketWithNoShortOverallDeadline()async throws {
        let (reader,peer)=try connectedSockets()
        defer{_ = close(reader);_ = close(peer)}
        let started=AsyncStream<Void>.makeStream()
        let task=Task {
            try await BlockingIO.run {
                let timer=TransferProgressDeadline(now:ProcessInfo.processInfo.systemUptime,remaining:Date.distantFuture.timeIntervalSinceNow,idle:3)
                defer{started.continuation.finish()}
                started.continuation.yield(())
                try Self.waitForInput(reader,timer:timer)
            }
        }
        var events=started.stream.makeAsyncIterator()
        _=await events.next()
        task.cancel()
        do {
            try await task.value
            XCTFail("Cancellation must unwind the socket wait")
        } catch is CancellationError {}
        let end:Void?=await events.next()
        XCTAssertNil(end)
    }
}
