import Foundation
import XCTest
@testable import GarlicCore

final class ServerLoadPolicyTests:XCTestCase {
    func testOraclePreflightUsesOnlyFreshAggregateLoad() {
        let now=Date(timeIntervalSince1970:10000)
        func decision(_ queued:Int,_ workers:Int=10,_ age:TimeInterval=0)->TransferOraclePreflight.Decision {
            TransferOraclePreflight.decision(queued:queued,workers:workers,timestamp:now.addingTimeInterval(-age),now:now)
        }
        XCTAssertEqual(decision(0),.ready)
        XCTAssertEqual(decision(99),.ready)
        XCTAssertEqual(decision(100),.warn)
        XCTAssertEqual(decision(299),.warn)
        XCTAssertEqual(decision(300),.deferTransfer)
        XCTAssertEqual(decision(1131),.deferTransfer)
        XCTAssertEqual(decision(0,0),.deferTransfer)
        XCTAssertEqual(decision(1131,10,61),.unknown)
        XCTAssertEqual(decision(1131,10,-6),.unknown)
        XCTAssertEqual(decision(-1),.unknown)
        XCTAssertEqual(decision(10,-1),.unknown)
    }
    func testPriorityTransferStillRequiresWorkers() {
        let now=Date(timeIntervalSince1970:10000)
        XCTAssertEqual(TransferOraclePreflight.decision(queued:1000,workers:5,timestamp:now,now:now,priority:true),.ready)
        XCTAssertEqual(TransferOraclePreflight.decision(queued:1000,workers:0,timestamp:now,now:now,priority:true),.deferTransfer)
        XCTAssertEqual(TransferOraclePreflight.decision(queued:1000,workers:5,timestamp:now.addingTimeInterval(-61),now:now,priority:true),.unknown)
        XCTAssertEqual(TransferOraclePreflight.decision(queued:1000,workers:5,timestamp:now,now:now),.deferTransfer)
    }
    func testFreeQueueMonitorCadence() {
        XCTAssertEqual(FreeQueuePolicy.limit,500)
        XCTAssertEqual(FreeQueuePolicy.highTrafficThreshold,400)
        XCTAssertEqual(FreeQueuePolicy.refreshInterval(count:250,failed:false),15)
        XCTAssertEqual(FreeQueuePolicy.refreshInterval(count:nil,failed:false),15)
        XCTAssertEqual(FreeQueuePolicy.refreshInterval(count:399,failed:false),15)
        XCTAssertEqual(FreeQueuePolicy.refreshInterval(count:400,failed:false),10)
        XCTAssertEqual(FreeQueuePolicy.refreshInterval(count:500,failed:false),10)
        XCTAssertEqual(FreeQueuePolicy.refreshInterval(count:500,failed:true),20)
    }
    func testFreeQueueTransferAdmission() {
        XCTAssertFalse(FreeQueuePolicy.blocksNewTransfer(official:true,local:false,freeCount:499,priority:false))
        XCTAssertTrue(FreeQueuePolicy.blocksNewTransfer(official:true,local:false,freeCount:500,priority:false))
        XCTAssertTrue(FreeQueuePolicy.blocksNewTransfer(official:true,local:false,freeCount:501,priority:false))
        XCTAssertFalse(FreeQueuePolicy.blocksNewTransfer(official:true,local:false,freeCount:nil,priority:false))
        XCTAssertFalse(FreeQueuePolicy.blocksNewTransfer(official:true,local:false,freeCount:500,priority:true))
        XCTAssertFalse(FreeQueuePolicy.blocksNewTransfer(official:true,local:true,freeCount:500,priority:false))
        XCTAssertFalse(FreeQueuePolicy.blocksNewTransfer(official:false,local:false,freeCount:500,priority:false))
    }
    func testServerFreeQueueClosureOverridesFallback() throws {
        let now=Date(timeIntervalSince1970:10000)
        for closed in [true,false] {
            let data=Data("{\"queued\":168,\"free_queued\":100,\"workers_online\":25,\"timestamp\":10000,\"free_queue_closed\":\(closed)}".utf8)
            let snapshot=try TransferOracleQueueSnapshot.parse(data)
            XCTAssertEqual(snapshot.freeQueueClosed,closed)
            XCTAssertEqual(FreeQueuePolicy.blocksNew(freeQueued:100,timestamp:now,now:now,priority:false,closed:closed),closed)
        }
        XCTAssertTrue(FreeQueuePolicy.blocksNew(freeQueued:nil,timestamp:now,now:now,priority:false,closed:true))
        XCTAssertFalse(FreeQueuePolicy.blocksNew(freeQueued:501,timestamp:now,now:now,priority:false,closed:false))
        XCTAssertFalse(FreeQueuePolicy.blocksNew(freeQueued:100,timestamp:now,now:now,priority:true,closed:true))
        XCTAssertFalse(FreeQueuePolicy.blocksNew(freeQueued:100,timestamp:now.addingTimeInterval(-61),now:now,priority:false,closed:true))
        XCTAssertTrue(FreeQueuePolicy.blocksNewTransfer(official:true,local:false,freeCount:100,priority:false,closed:true))
        XCTAssertFalse(FreeQueuePolicy.blocksNewTransfer(official:true,local:false,freeCount:501,priority:false,closed:false))
        XCTAssertFalse(FreeQueuePolicy.blocksNewTransfer(official:true,local:true,freeCount:100,priority:false,closed:true))
        XCTAssertFalse(FreeQueuePolicy.blocksNewTransfer(official:false,local:false,freeCount:100,priority:false,closed:true))
        XCTAssertFalse(FreeQueuePolicy.blocksNewTransfer(official:true,local:false,freeCount:100,priority:true,closed:true))
        let legacy=try TransferOracleQueueSnapshot.parse(Data("{\"queued\":500,\"free_queued\":500,\"workers_online\":25,\"timestamp\":10000}".utf8))
        XCTAssertNil(legacy.freeQueueClosed)
        XCTAssertTrue(FreeQueuePolicy.blocksNew(freeQueued:legacy.freeQueued,timestamp:legacy.updatedAt,now:now,priority:false,closed:legacy.freeQueueClosed))
    }
    func testFreeQueueLimitAndPriority() {
        let now=Date(timeIntervalSince1970:10000)
        func blocks(_ count:Int?,priority:Bool=false,age:TimeInterval=0)->Bool {
            FreeQueuePolicy.blocksNew(freeQueued:count,timestamp:now.addingTimeInterval(-age),now:now,priority:priority)
        }
        XCTAssertFalse(blocks(499))
        XCTAssertTrue(blocks(500))
        XCTAssertTrue(blocks(501))
        XCTAssertFalse(blocks(500,priority:true))
        XCTAssertFalse(blocks(nil))
        XCTAssertFalse(blocks(500,age:61))
        XCTAssertFalse(blocks(500,age:-6))
        XCTAssertNil(FreeQueuePolicy.freshCount(-1,timestamp:now,now:now))
        XCTAssertEqual(QueueWindow.next(known:[1],pending:[2],active:Set<Int>(),submitting:nil,limit:1,allowNew:false),1)
        XCTAssertNil(QueueWindow.next(known:[],pending:[2],active:Set<Int>(),submitting:nil,limit:1,allowNew:false))
    }
    func testCongestionAndRecovery() {
        XCTAssertFalse(ServerLoadPolicy.congested(queued:11,workers:110,previouslyCongested:false))
        XCTAssertTrue(ServerLoadPolicy.congested(queued:50,workers:100,previouslyCongested:false))
        XCTAssertTrue(ServerLoadPolicy.congested(queued:26,workers:100,previouslyCongested:true))
        XCTAssertFalse(ServerLoadPolicy.congested(queued:25,workers:100,previouslyCongested:true))
        XCTAssertTrue(ServerLoadPolicy.congested(queued:0,workers:0,previouslyCongested:false))
    }
    func testPriorityAndUnavailableStats() {
        XCTAssertFalse(ServerLoadPolicy.allowsFast(priority:false,congested:true,statsAvailable:true))
        XCTAssertFalse(ServerLoadPolicy.allowsFast(priority:false,congested:false,statsAvailable:false))
        XCTAssertTrue(ServerLoadPolicy.allowsFast(priority:true,congested:true,statsAvailable:false))
        XCTAssertFalse(ServerLoadPolicy.allowsFast(priority:false,congested:false,statsAvailable:true))
        XCTAssertTrue(ServerLoadPolicy.allowsFast(priority:false,congested:true,statsAvailable:true,developerOverride:true))
        XCTAssertTrue(ServerLoadPolicy.allowsFast(priority:false,congested:true,statsAvailable:false,developerOverride:true))
        XCTAssertFalse(ServerLoadPolicy.allowsFast(priority:false,congested:true,statsAvailable:true,developerOverride:false))
    }
    func testFreshnessAndDrainingExistingJobs() {
        let now=Date(timeIntervalSince1970:10000)
        XCTAssertTrue(ServerLoadPolicy.fresh(timestamp:now.addingTimeInterval(-300),now:now))
        XCTAssertFalse(ServerLoadPolicy.fresh(timestamp:now.addingTimeInterval(-601),now:now))
        XCTAssertNil(QueueWindow.next(known:[1,2],pending:[3],active:Set([1,2]),submitting:nil,limit:1))
        XCTAssertNil(QueueWindow.next(known:[2],pending:[3],active:Set([2]),submitting:nil,limit:1))
        XCTAssertEqual(QueueWindow.next(known:[],pending:[3],active:Set<Int>(),submitting:nil,limit:1),3)
    }
}
