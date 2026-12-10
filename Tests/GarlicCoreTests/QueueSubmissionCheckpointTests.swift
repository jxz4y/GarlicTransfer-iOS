import Foundation
import XCTest
@testable import GarlicCore

final class QueueSubmissionCheckpointTests:XCTestCase {
    private struct Entry:QueueSubmissionEntry,Codable,Equatable {
        var id=UUID()
        var phase="submitting"
        var job:Job?
        var batch=UUID()
    }

    private enum DiskFailure:Error {case write}

    func testHostedServerChangeAllowsOnlyUnsubmittedPendingInputsAndTerminalItems() {
        XCTAssertFalse(QueueRecovery.blocksHostedServerChange(phase:"pending",hasRemoteBinding:false,hasOutput:false))
        XCTAssertTrue(QueueRecovery.blocksHostedServerChange(phase:"pending",hasRemoteBinding:true,hasOutput:false))
        XCTAssertTrue(QueueRecovery.blocksHostedServerChange(phase:"pending",hasRemoteBinding:false,hasOutput:true))
        for phase in ["submitting","known","failed","local-interrupted","unknown"] {
            XCTAssertTrue(QueueRecovery.blocksHostedServerChange(phase:phase,hasRemoteBinding:false,hasOutput:false),phase)
            XCTAssertTrue(QueueRecovery.blocksHostedServerChange(phase:phase,hasRemoteBinding:true,hasOutput:false),phase)
        }
        for phase in ["done",QueueRecovery.savedInputPhase] {
            XCTAssertFalse(QueueRecovery.blocksHostedServerChange(phase:phase,hasRemoteBinding:true,hasOutput:true),phase)
        }
    }

    func testOnlyConfirmedFailedHostedJobsCanBeResetForServerChange() {
        XCTAssertTrue(QueueRecovery.canResetConfirmedHostedFailure(phase:"failed",hasJob:true,hasOutput:false,unavailable:false))
        for phase in ["pending","known","submitting","local-interrupted","done","saved-input","unknown"] {
            XCTAssertFalse(QueueRecovery.canResetConfirmedHostedFailure(phase:phase,hasJob:true,hasOutput:false,unavailable:false),phase)
        }
        XCTAssertFalse(QueueRecovery.canResetConfirmedHostedFailure(phase:"failed",hasJob:false,hasOutput:false,unavailable:false))
        XCTAssertFalse(QueueRecovery.canResetConfirmedHostedFailure(phase:"failed",hasJob:true,hasOutput:true,unavailable:false))
        XCTAssertFalse(QueueRecovery.canResetConfirmedHostedFailure(phase:"failed",hasJob:true,hasOutput:false,unavailable:true))
        XCTAssertFalse(QueueRecovery.blocksHostedServerChange(phase:"pending",hasRemoteBinding:false,hasOutput:false))
    }

    func testFailedResetLeavesBatchUnconfirmedInMemoryAndOnDisk()throws {
        let before=[Entry(),Entry()]
        var visible=before
        var disk=before
        let ids=Set(before.map(\.id))
        XCTAssertThrowsError(visible=try QueueSubmissionCheckpoint.reset(visible,ids:ids,clearBatch:{$0.batch=UUID()},write:{_ in
            throw DiskFailure.write
        }))
        XCTAssertEqual(visible,before)
        XCTAssertEqual(disk,before)
        XCTAssertTrue(visible.allSatisfy {QueueRecovery.blocksNewSubmissions(phase:$0.phase,hasJob:$0.job != nil)})
        visible=try QueueSubmissionCheckpoint.reset(visible,ids:ids,clearBatch:{$0.batch=UUID()},write:{disk=$0})
        XCTAssertEqual(visible,disk)
        XCTAssertTrue(visible.allSatisfy{$0.phase=="pending"})
    }

    func testAcceptedBatchRecoversFromReceiptAfterCheckpointWriteFailure()throws {
        let disk=[Entry(),Entry()]
        var visible=disk
        var receiptData:Data?
        let job=Job(job_id:"accepted-batch",job_token:"original-token")
        let acceptance=QueueSubmissionCheckpoint.Acceptance(ids:Set(disk.map(\.id)),job:job)
        XCTAssertThrowsError(try QueueSubmissionCheckpoint.record(acceptance,items:visible,publish:{visible=$0},write:{_ in
            throw DiskFailure.write
        },writeReceipt:{receiptData=try JSONEncoder().encode($0)})) {
            XCTAssertEqual(($0 as? QueueSubmissionCheckpoint.WriteFailure)?.receiptSaved,true)
        }
        XCTAssertTrue(visible.allSatisfy{$0.phase=="known" && $0.job==job})
        XCTAssertEqual(visible.map(\.batch),disk.map(\.batch))
        let recovered=try JSONDecoder().decode(QueueSubmissionCheckpoint.Acceptance.self,from:XCTUnwrap(receiptData))
        XCTAssertEqual(try recovered.applying(to:disk),visible)
        XCTAssertNil(try recovered.applying(to:visible))
        XCTAssertThrowsError(try recovered.applying(to:Array(disk.prefix(1))))
    }

    func testBothWritesFailKnownJobRemainsInMemoryAndDiskBlocksNewSubmission() {
        let disk=[Entry()]
        var visible=disk
        let job=Job(job_id:"accepted",job_token:"token")
        let acceptance=QueueSubmissionCheckpoint.Acceptance(ids:Set(disk.map(\.id)),job:job)
        XCTAssertThrowsError(try QueueSubmissionCheckpoint.record(acceptance,items:visible,publish:{visible=$0},write:{_ in
            throw DiskFailure.write
        },writeReceipt:{_ in throw DiskFailure.write})) {
            XCTAssertEqual(($0 as? QueueSubmissionCheckpoint.WriteFailure)?.receiptSaved,false)
        }
        XCTAssertEqual(visible[0].job,job)
        XCTAssertTrue(QueueRecovery.blocksNewSubmissions(phase:disk[0].phase,hasJob:disk[0].job != nil))
    }
}
