import XCTest
@testable import GarlicCore

final class GarlicSavesAccountTests:XCTestCase {
    private func decode(_ text:String)throws->GarlicSavesAccount {
        try JSONDecoder().decode(GarlicSavesAccount.self,from:Data(text.utf8))
    }
    func testOwnerExample()throws {
        let account=try decode(#"{"username":"example","supporter":true,"supporter_until":"2026-12-21T00:00:00Z","subscription_type":"monthly","auto_renew":true,"next_renewal":"2026-12-21T00:00:00Z"}"#)
        let now=try XCTUnwrap(GarlicSavesAccount.date("2026-12-03T00:00:00Z"))
        XCTAssertTrue(account.activePriority(at:now))
        let membership=try XCTUnwrap(account.membership(at:now))
        XCTAssertEqual(membership.daysRemaining(at:now),18)
        XCTAssertEqual(membership.renewalLabel,"On")
        XCTAssertEqual(membership.nextRenewal,membership.expiresAt)
        XCTAssertNil(membership.remainingFraction(at:now))
        let expired=now.addingTimeInterval(30*86400)
        XCTAssertFalse(account.activePriority(at:expired))
        XCTAssertTrue(try XCTUnwrap(account.membership(at:expired)).expired(at:expired))
    }
    func testRegularAndNullableBilling()throws {
        let regular=try decode(#"{"username":"regular","supporter":false,"supporter_until":null,"subscription_type":null,"auto_renew":null,"next_renewal":null}"#)
        XCTAssertFalse(regular.activePriority())
        XCTAssertNil(regular.membership())
        let unknown=try decode(#"{"username":"priority","supporter":true,"supporter_until":null,"subscription_type":"monthly","auto_renew":null,"next_renewal":null}"#)
        XCTAssertTrue(unknown.activePriority())
        XCTAssertEqual(unknown.membership()?.renewalLabel,"Not verified")
        XCTAssertNil(unknown.membership()?.daysRemaining(at:Date()))
    }
    func testOneTimeAndCanceled()throws {
        let now=try XCTUnwrap(GarlicSavesAccount.date("2026-12-03T00:00:00Z"))
        let once=try decode(#"{"username":"one","supporter":true,"supporter_until":"2026-12-21T00:00:00.000Z","subscription_type":"one_time","auto_renew":false,"next_renewal":null}"#)
        XCTAssertEqual(once.membership(at:now)?.renewalLabel,"Not applicable")
        let canceled=try decode(#"{"username":"monthly","supporter":true,"supporter_until":"2026-12-21T00:00:00Z","subscription_type":"monthly","auto_renew":false,"next_renewal":null}"#)
        XCTAssertEqual(canceled.membership(at:now)?.renewalLabel,"Off")
        let malformed=try decode(#"{"username":"bad","supporter":true,"supporter_until":"bad"}"#)
        XCTAssertFalse(malformed.activePriority(at:now))
    }
    func testAuthorizationRequiresLiveVerification() {
        typealias State = GarlicSavesAuthorizationState
        XCTAssertEqual(State.resolve(hasCredentials:false,checking:false,verified:false,rejected:false,unavailable:false),.missing)
        XCTAssertEqual(State.resolve(hasCredentials:true,checking:false,verified:false,rejected:false,unavailable:false),.unavailable)
        XCTAssertEqual(State.resolve(hasCredentials:true,checking:true,verified:false,rejected:false,unavailable:false),.checking)
        XCTAssertEqual(State.resolve(hasCredentials:true,checking:true,verified:true,rejected:false,unavailable:false),.checking)
        XCTAssertEqual(State.resolve(hasCredentials:true,checking:false,verified:true,rejected:false,unavailable:false),.verified)
        XCTAssertEqual(State.resolve(hasCredentials:true,checking:false,verified:false,rejected:true,unavailable:true),.rejected)
        XCTAssertEqual(State.resolve(hasCredentials:true,checking:false,verified:false,rejected:false,unavailable:true),.unavailable)
    }
    func testRejectedAuthorizationStaysBlockedWhileChecking() {
        typealias State=GarlicSavesAuthorizationState
        XCTAssertEqual(State.resolve(hasCredentials:true,checking:true,verified:false,rejected:true,unavailable:true),.rejected)
        XCTAssertFalse(State.allowsRemoteWork(hasCredentials:true,rejected:true))
        XCTAssertFalse(State.allowsRemoteWork(hasCredentials:false,rejected:false))
        XCTAssertTrue(State.allowsRemoteWork(hasCredentials:true,rejected:false))
        XCTAssertTrue(State.isInstallationMismatch(WorkerError.http(403,State.installationMismatchMessage)))
        XCTAssertFalse(State.isInstallationMismatch(WorkerError.http(403,"Operation denied")))
        XCTAssertTrue(State.needsAccountVerification(WorkerError.http(403,"Operation denied")))
        XCTAssertFalse(State.needsAccountVerification(URLError(.notConnectedToInternet)))
        let pairing=WorkerPairingJobInterrupted(job:Job(job_id:"accepted",job_token:nil),reason:"Forbidden",authorizationRelated:true)
        XCTAssertTrue(State.needsAccountVerification(pairing))
    }
    func testAuthorizationRejectionIsNotNetworkFailure() {
        XCTAssertTrue(GarlicSavesAuthorizationState.isRejection(WorkerError.http(401,"Unauthorized")))
        XCTAssertTrue(GarlicSavesAuthorizationState.isRejection(WorkerError.http(403,"Forbidden")))
        for code in [404,429,500,502,503] {
            XCTAssertFalse(GarlicSavesAuthorizationState.isRejection(WorkerError.http(code,"Unavailable")))
        }
        XCTAssertFalse(GarlicSavesAuthorizationState.isRejection(URLError(.notConnectedToInternet)))
    }
}
