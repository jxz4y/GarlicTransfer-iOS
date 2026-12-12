import Foundation
import XCTest
@testable import GarlicCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class ContractURLProtocol:URLProtocol {
    private static let lock=NSLock()
    private static var routes:[String:(URLRequest)->(Int,[String:String],Data)?]=[:]

    static func set(_ host:String,_ route:((URLRequest)->(Int,[String:String],Data)?)?) {
        lock.withLock {routes[host]=route}
    }
    override class func canInit(with request:URLRequest)->Bool {true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func startLoading() {
        guard let url=request.url,let host=url.host,
              let route=Self.lock.withLock({Self.routes[host]}) else {
            client?.urlProtocol(self,didFailWithError:URLError(.unsupportedURL))
            return
        }
        guard let (code,headers,body)=route(request) else {
            client?.urlProtocol(self,didFailWithError:URLError(.networkConnectionLost))
            return
        }
        if code == -1 {return} // Deliberately leave this request active until cancelled.
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:url,statusCode:code,httpVersion:nil,headerFields:headers)!,cacheStoragePolicy:.notAllowed)
        if !body.isEmpty {client?.urlProtocol(self,didLoad:body)}
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class RequestCounter:@unchecked Sendable {
    private let lock=NSLock()
    private var count=0
    func add() {lock.withLock{count+=1}}
    var value:Int {lock.withLock{count}}
}

final class WorkerAPIContractTests:XCTestCase {
    func testAuthorizationResponsePolicyAndExpiry()throws {
        for (status,error):(Int,DeviceAuthorizationError) in [(400,.invalidRequest),(403,.denied),(404,.missingCode),(410,.expiredCode)] {
            XCTAssertThrowsError(try WorkerAuthorizationPolicy.poll(status:status,interval:3,retryAfter:nil)) {
                XCTAssertEqual($0 as? DeviceAuthorizationError,error)
            }
        }
        for (status,header,expected):(Int,String?,TimeInterval) in [(202,nil,5),(429,nil,5),(429,"60",60)] {
            guard case .wait(let seconds)=try WorkerAuthorizationPolicy.poll(status:status,interval:5,retryAfter:header) else {
                return XCTFail("Expected another poll")
            }
            XCTAssertEqual(seconds,expected)
        }
        let now=Date()
        XCTAssertThrowsError(try WorkerAuthorizationPolicy.nextPoll(now:now,wait:3,deadline:now.addingTimeInterval(2)))
    }

    func testInstallationHeaderMatchesAuthenticatedKey() {
        let identity=Credentials(worker_key:"worker-key",installation_id:"installation-1",username:"owner")
        let worker=WorkerClient(credentials:identity)
        for path in ["api/v1/account","api/v1/jobs","api/v1/jobs/known/result","api/upload/init","api/upload/id/chunk/0","api/upload/id/complete"] {
            let request=worker.request(path,key:"worker-key",token:"job-token")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Installation-Id"),"installation-1")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Worker-Key"),"worker-key")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Job-Token"),"job-token")
        }
        XCTAssertNil(worker.request("api/v1/device/code").value(forHTTPHeaderField:"X-Installation-Id"))
        XCTAssertNil(worker.request("api/v1/jobs",key:"other-key").value(forHTTPHeaderField:"X-Installation-Id"))
        let manual=WorkerClient(credentials:Credentials(worker_key:"manual",installation_id:"",username:nil))
        XCTAssertNil(manual.request("api/v1/jobs",key:"manual").value(forHTTPHeaderField:"X-Installation-Id"))
        XCTAssertFalse(WorkerClient.validInstallationID("bad\nheader"))
        let rotated=Credentials(worker_key:"new",installation_id:"installation-2",username:"owner")
        XCTAssertEqual(worker.request("api/v1/jobs/job",key:"new",replacement:rotated).value(forHTTPHeaderField:"X-Installation-Id"),"installation-2")
    }

    func testCustomOriginRequestsUseSelectedHostAndMatchingInstallation()throws {
        let official=Credentials(worker_key:"official-key",installation_id:"official-installation",username:"owner")
        let custom=Credentials(worker_key:"custom-key",installation_id:"custom-installation",username:"owner")
        let origin=try OnlineNetworkSettings.origin("https://custom.example.test")
        let officialClient=WorkerClient(credentials:official)
        let customClient=WorkerClient(origin:origin,credentials:custom)
        for path in ["api/v1/account","api/v1/jobs","api/v1/jobs/known","api/v1/jobs/known/result","api/upload/init"] {
            let officialRequest=officialClient.request(path,key:official.worker_key)
            let customRequest=customClient.request(path,key:custom.worker_key)
            XCTAssertEqual(officialRequest.url?.host,OnlineNetworkSettings.defaultOrigin.host)
            XCTAssertEqual(customRequest.url?.host,origin.host)
            XCTAssertEqual(customRequest.url?.path,"/"+path)
            XCTAssertEqual(officialRequest.value(forHTTPHeaderField:"X-Installation-Id"),official.installation_id)
            XCTAssertEqual(customRequest.value(forHTTPHeaderField:"X-Installation-Id"),custom.installation_id)
            XCTAssertEqual(customRequest.value(forHTTPHeaderField:"X-Worker-Key"),custom.worker_key)
            XCTAssertNil(customClient.request(path,key:official.worker_key).value(forHTTPHeaderField:"X-Installation-Id"))
        }
        let request=customClient.request("api/v1/device/code",method:"POST")
        XCTAssertNil(request.value(forHTTPHeaderField:"X-Worker-Key"))
        XCTAssertNil(request.value(forHTTPHeaderField:"X-Installation-Id"))
    }

    func testCustomOriginRejectsCrossOriginApprovalURL()async {
        let (worker,host)=client {request in
            XCTAssertEqual(request.url?.path,"/api/v1/device/code")
            XCTAssertNil(request.value(forHTTPHeaderField:"X-Worker-Key"))
            return (200,[:],Data(#"{"device_code":"fixture","user_code":"ABCD-EFGH","verification_uri":"https://garlicsaves.com/device","expires_in":600,"interval":3}"#.utf8))
        }
        defer{ContractURLProtocol.set(host,nil)}
        do {
            _=try await worker.authorize()
            XCTFail("A custom server must not redirect device approval to the official server")
        } catch {
            guard case WorkerError.invalid=error else{return XCTFail("Unexpected error type")}
        }
    }

    func testCustomOriginCodeRequest404IsNotReportedAsMissingIssuedCode()async {
        let calls=RequestCounter()
        let (worker,host)=client {request in
            calls.add()
            XCTAssertEqual(request.url?.path,"/api/v1/device/code")
            XCTAssertEqual(request.httpMethod,"POST")
            return (404,[:],Data())
        }
        defer{ContractURLProtocol.set(host,nil)}
        do {
            _=try await worker.authorize()
            XCTFail("Expected custom server code endpoint error")
        } catch {XCTAssertEqual(error as? DeviceAuthorizationError,.customCodeEndpointNotFound)}
        XCTAssertEqual(calls.value,1)
    }

    func testCustomOriginPoll404StopsWithoutRetryOrFallback()async throws {
        let calls=RequestCounter()
        let (worker,host)=client {request in
            calls.add()
            XCTAssertEqual(request.httpMethod,"POST")
            XCTAssertNil(request.value(forHTTPHeaderField:"X-Worker-Key"))
            if request.url?.path=="/api/v1/device/code",let host=request.url?.host {
                let payload=["device_code":"fixture","user_code":"ABCD-EFGH","verification_uri":"https://"+host+"/device"]
                return (200,[:],(try? JSONSerialization.data(withJSONObject:payload)) ?? Data())
            }
            XCTAssertEqual(request.url?.path,"/api/v1/device/token")
            return (404,[:],Data())
        }
        defer{ContractURLProtocol.set(host,nil)}
        let code=try await worker.authorize()
        do {
            _=try await worker.waitForAuthorization(code)
            XCTFail("Expected custom server token endpoint error")
        } catch {XCTAssertEqual(error as? DeviceAuthorizationError,.customTokenEndpointNotFound)}
        XCTAssertEqual(calls.value,2)
    }

    func testDeviceCodeRequestHasDeadlineAndNoCredentialHeaders()async {
        let requests=RequestCounter()
        let (worker,host)=client {request in
            requests.add()
            XCTAssertEqual(request.url?.path,"/api/v1/device/code")
            XCTAssertEqual(request.httpMethod,"POST")
            XCTAssertNil(request.value(forHTTPHeaderField:"X-Worker-Key"))
            XCTAssertNil(request.value(forHTTPHeaderField:"X-Installation-Id"))
            XCTAssertLessThanOrEqual(request.timeoutInterval,1)
            return (-1,[:],Data())
        }
        defer{ContractURLProtocol.set(host,nil)}
        let start=ContinuousClock.now
        do {
            _=try await worker.authorize(deadline:start.advanced(by:.seconds(1)))
            XCTFail("Expected bounded device-code request")
        } catch {XCTAssertTrue(error.localizedDescription.contains("timed out"))}
        XCTAssertLessThan(start.duration(to:.now),.seconds(3))
        XCTAssertEqual(requests.value,1)
    }

    func testAccountVerificationHasHardDeadline()async {
        let requests=RequestCounter()
        let (worker,host)=client {request in
            requests.add()
            XCTAssertEqual(request.url?.path,"/api/v1/account")
            XCTAssertEqual(request.httpMethod,"GET")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Worker-Key"),"replacement")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Installation-Id"),"new-installation")
            return (-1,[:],Data())
        }
        defer{ContractURLProtocol.set(host,nil)}
        let replacement=Credentials(worker_key:"replacement",installation_id:"new-installation",username:"owner")
        let start=ContinuousClock.now
        do {
            _=try await worker.accountStatus(key:replacement.worker_key,replacement:replacement,deadline:start.advanced(by:.seconds(1)))
            XCTFail("Expected bounded account verification")
        } catch {
            XCTAssertFalse(GarlicSavesAuthorizationState.isRejection(error))
            XCTAssertEqual((error as? URLError)?.code,.timedOut)
        }
        XCTAssertLessThan(start.duration(to:.now),.seconds(3))
        XCTAssertEqual(requests.value,1)
    }

    func testAuthorizationCancelledBeforePolling()async throws {
        let code=try JSONDecoder().decode(DeviceCode.self,from:Data(#"{"device_code":"x","user_code":"y","verification_uri":"https://example.test","interval":3}"#.utf8))
        let client=WorkerClient()
        let task=Task {try await client.waitForAuthorization(code)}
        task.cancel()
        do {_=try await task.value; XCTFail("Expected cancellation")}
        catch is CancellationError {}
    }

    func testDeviceAndSubmissionLimits()async throws {
        let limits=WorkerAPILimits()
        let origin=URL(string:"https://limits.example.test")!,now=Date()
        for _ in 0..<20 {try await limits.reserveDeviceCode(origin:origin,now:now)}
        do {try await limits.reserveDeviceCode(origin:origin,now:now);XCTFail("Expected local request limit")}
        catch {XCTAssertEqual(error as? DeviceAuthorizationError,.requestLimit)}
        try await limits.reserveDeviceCode(origin:origin,now:now.addingTimeInterval(3600))
        _=await limits.throttleSubmission(origin:origin,retryAfter:"60",now:now)
        do {try await limits.checkSubmission(origin:origin,now:now);XCTFail("Expected submission cooldown")}
        catch let error as WorkerSubmissionRateLimit {XCTAssertEqual(error.retryAfter,60,accuracy:0.01)}
        try await limits.checkSubmission(origin:origin,now:now.addingTimeInterval(60))
    }

    func testReplacementCredentialsRequireOriginalIdentityAndKnownJobs()throws {
        let old=Credentials(worker_key:"old",installation_id:"1",username:"owner")
        let same=Credentials(worker_key:"new",installation_id:"1",username:"owner")
        let replacement=Credentials(worker_key:"new",installation_id:"2",username:"owner")
        let other=Credentials(worker_key:"new",installation_id:"1",username:"other")
        XCTAssertTrue(try WorkerReauthorization.requiresJobVerification(previous:old,replacement:same,hasBoundWork:true,hasUnidentifiedWork:true))
        XCTAssertTrue(try WorkerReauthorization.requiresJobVerification(previous:old,replacement:replacement,hasBoundWork:true,hasUnidentifiedWork:false))
        XCTAssertThrowsError(try WorkerReauthorization.requiresJobVerification(previous:old,replacement:replacement,hasBoundWork:true,hasUnidentifiedWork:true))
        XCTAssertThrowsError(try WorkerReauthorization.requiresJobVerification(previous:old,replacement:other,hasBoundWork:true,hasUnidentifiedWork:false))
    }

    private func client(_ route:@escaping (URLRequest)->(Int,[String:String],Data)?) -> (WorkerClient,String) {
        let host=UUID().uuidString.lowercased()+".test"
        ContractURLProtocol.set(host,route)
        let configuration=URLSessionConfiguration.ephemeral
        configuration.protocolClasses=[ContractURLProtocol.self]
        return (WorkerClient(origin:URL(string:"https://"+host)!,configuration:configuration),host)
    }

    func testReplacementErrorRedactsInstallationAndJobCredentials()async {
        let (worker,host)=client {_ in (403,[:],Data(#"{"error":"Denied installation demo-install and job demo-job with demo-worker and demo-token"}"#.utf8))}
        defer{ContractURLProtocol.set(host,nil)}
        let replacement=Credentials(worker_key:"demo-worker",installation_id:"demo-install",username:"owner")
        do {
            try await worker.verifyAccess(to:Job(job_id:"demo-job",job_token:"demo-token"),key:replacement.worker_key,replacement:replacement)
            XCTFail("Expected authorization error")
        } catch {
            guard case WorkerError.http(403,let reason)=error else{return XCTFail("Unexpected error type")}
            XCTAssertEqual(reason,"Denied installation [hidden] and job [hidden] with [hidden] and [hidden]")
        }
    }

    func testReplacementCanPreserveMissingJobAfterLiveAccountVerification()async throws {
        let requests=RequestCounter()
        let (worker,host)=client {request in
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Worker-Key"),"replacement")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Installation-Id"),"new-installation")
            requests.add()
            switch request.url?.path {
            case "/api/v1/jobs/missing":
                XCTAssertEqual(request.value(forHTTPHeaderField:"X-Job-Token"),"original-token")
                return (404,[:],Data(#"{"error":"Job not found"}"#.utf8))
            case "/api/v1/account":
                return (200,[:],Data(#"{"username":"owner","supporter":false}"#.utf8))
            default:return nil
            }
        }
        defer{ContractURLProtocol.set(host,nil)}
        let old=Credentials(worker_key:"old",installation_id:"old-installation",username:"owner")
        let replacement=Credentials(worker_key:"replacement",installation_id:"new-installation",username:"owner")
        let job=Job(job_id:"missing",job_token:"original-token")
        let missing=try await worker.verifyReplacement(replacement,previous:old,jobs:[job,job],hasBoundWork:true,hasUnidentifiedWork:false,allowMissingJobs:true)
        XCTAssertEqual(missing,Set([job]))
        XCTAssertEqual(requests.value,2)
        do {
            _=try await worker.verifyReplacement(replacement,previous:old,jobs:[job],hasBoundWork:true,hasUnidentifiedWork:false)
            XCTFail("Strict replacement must still reject a missing job")
        } catch {
            guard case WorkerError.http(404,_)=error else{return XCTFail(error.localizedDescription)}
        }
    }

    func testReplacementCanPreserveForbiddenOldInstallationJob()async throws {
        let requests=RequestCounter()
        let (worker,host)=client {request in
            requests.add()
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Worker-Key"),"replacement")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Installation-Id"),"new-installation")
            switch request.url?.path {
            case "/api/v1/jobs/old-job":
                return (403,[:],Data(#"{"error":"Forbidden"}"#.utf8))
            case "/api/v1/account":
                return (200,[:],Data(#"{"username":"owner","supporter":false}"#.utf8))
            default:return nil
            }
        }
        defer{ContractURLProtocol.set(host,nil)}
        let old=Credentials(worker_key:"old",installation_id:"old-installation",username:"owner")
        let replacement=Credentials(worker_key:"replacement",installation_id:"new-installation",username:"owner")
        let job=Job(job_id:"old-job",job_token:"original-token")
        let inaccessible=try await worker.verifyReplacement(replacement,previous:old,jobs:[job],hasBoundWork:true,hasUnidentifiedWork:false,allowMissingJobs:true)
        XCTAssertEqual(inaccessible,Set([job]))
        XCTAssertEqual(requests.value,2)
    }

    func testSameInstallationReplacementDeniedOnSecondOutstandingJob()async {
        for status in [403,404] {
            await checkSameInstallationReplacementDenial(status)
        }
    }

    private func checkSameInstallationReplacementDenial(_ status:Int)async {
        let requests=RequestCounter()
        let (worker,host)=client {request in
            let path=request.url?.lastPathComponent
            XCTAssertEqual(request.httpMethod,"GET")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Worker-Key"),"replacement")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Installation-Id"),"same")
            requests.add()
            switch path {
            case "first-job":
                XCTAssertEqual(request.value(forHTTPHeaderField:"X-Job-Token"),"first-token")
                return (200,[:],Data(#"{"status":"running"}"#.utf8))
            case "second-job":
                XCTAssertEqual(request.value(forHTTPHeaderField:"X-Job-Token"),"second-token")
                return (status,[:],Data())
            default:
                XCTFail("Unexpected request")
                return nil
            }
        }
        defer{ContractURLProtocol.set(host,nil)}
        let old=Credentials(worker_key:"old",installation_id:"same",username:"owner")
        let replacement=Credentials(worker_key:"replacement",installation_id:"same",username:"owner")
        let first=Job(job_id:"first-job",job_token:"first-token")
        let second=Job(job_id:"second-job",job_token:"second-token")
        do {
            try await worker.verifyReplacement(replacement,previous:old,jobs:[first,first,second],
                                               hasBoundWork:true,hasUnidentifiedWork:false,allowMissingJobs:true)
            XCTFail("A replacement denied access to a job must not be saved")
        } catch {
            guard case WorkerError.http(let actual,_)=error else{return XCTFail(error.localizedDescription)}
            XCTAssertEqual(actual,status)
        }
        XCTAssertEqual(requests.value,2)
    }

    func testTransferQueuePreflightUsesOnlyRequiredFieldsWithoutCredentials()async throws {
        let calls=RequestCounter()
        let (worker,host)=client {request in
            calls.add()
            XCTAssertEqual(request.httpMethod,"GET")
            XCTAssertEqual(request.url?.path,"/api/v1/stats")
            XCTAssertNil(request.value(forHTTPHeaderField:"X-Worker-Key"))
            XCTAssertNil(request.value(forHTTPHeaderField:"X-Installation-Id"))
            XCTAssertLessThanOrEqual(request.timeoutInterval,12)
            return (200,[:],Data(#"{"queued":120,"workers_online":4,"timestamp":10000,"op_stats":"unrelated"}"#.utf8))
        }
        defer{ContractURLProtocol.set(host,nil)}
        let snapshot=try await worker.transferQueueSnapshot()
        XCTAssertEqual(snapshot.queued,120)
        XCTAssertEqual(snapshot.workersOnline,4)
        XCTAssertEqual(snapshot.updatedAt,Date(timeIntervalSince1970:10000))
        XCTAssertEqual(calls.value,1)
    }

    func testFastTransferQueueProbeHonorsShortDeadline()async {
        let calls=RequestCounter()
        let (worker,host)=client {request in
            calls.add()
            XCTAssertEqual(request.httpMethod,"GET")
            XCTAssertEqual(request.url?.path,"/api/v1/stats")
            XCTAssertLessThanOrEqual(request.timeoutInterval,1)
            return (-1,[:],Data())
        }
        defer{ContractURLProtocol.set(host,nil)}
        let start=ContinuousClock.now
        do {
            _=try await worker.transferQueueSnapshot(timeout:1)
            XCTFail("Expected queue probe timeout")
        } catch {}
        XCTAssertLessThan(start.duration(to:.now),.seconds(3))
        XCTAssertEqual(calls.value,1)
    }

    func testTransferJobProbeIsReadOnlyAndRejectsUnavailableEndpoint()async {
        let calls=RequestCounter()
        let (worker,host)=client {request in
            calls.add()
            XCTAssertEqual(request.httpMethod,"GET")
            XCTAssertEqual(request.url?.path,"/api/v1/jobs")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Worker-Key"),"dummy")
            return (503,[:],Data())
        }
        defer{ContractURLProtocol.set(host,nil)}
        do {
            try await worker.verifyTransferJobEndpoint(key:"dummy")
            XCTFail("Expected unavailable job endpoint")
        } catch {
            guard case WorkerError.http(503,_)=error else{return XCTFail(error.localizedDescription)}
        }
        XCTAssertEqual(calls.value,1)
    }

    func testTransferQueueRejectsMalformedOrNegativeFields()throws {
        for json in [#"{"queued":-1,"workers_online":2,"timestamp":10000}"#,
                     #"{"queued":1,"workers_online":-2,"timestamp":10000}"#,
                     #"{"queued":1,"workers_online":2}"#] {
            XCTAssertThrowsError(try TransferOracleQueueSnapshot.parse(Data(json.utf8)))
        }
    }

    func testUnconfirmedPairingCooldownIsSeparateAndExpires()async throws {
        let limits=WorkerAPILimits()
        let origin=URL(string:"https://ppr-cooldown.test")!
        let now=Date(timeIntervalSince1970:10000)
        await limits.deferUnconfirmedPairing(origin:origin,now:now)
        try await limits.checkSubmission(origin:origin,now:now)
        do {
            try await limits.checkPairingSubmission(origin:origin,now:now.addingTimeInterval(119))
            XCTFail("Expected reconnect cooldown")
        } catch {XCTAssertTrue(error.localizedDescription.contains("unconfirmed"))}
        try await limits.checkPairingSubmission(origin:origin,now:now.addingTimeInterval(120))
    }

    func testActivePairingPOSTExpiresWithoutRetry()async {
        let requests=RequestCounter()
        let (worker,host)=client {request in
            requests.add()
            XCTAssertEqual(request.httpMethod,"POST")
            XCTAssertLessThanOrEqual(request.timeoutInterval,1)
            return (-1,[:],Data())
        }
        defer{ContractURLProtocol.set(host,nil)}
        let start=ContinuousClock.now
        do {
            _=try await worker.derivePairingKeys(client:Data(count:16),server:Data(count:16),key:"dummy",deadline:Date().addingTimeInterval(1),report:{_ in})
            XCTFail("Expected an unconfirmed timed-out pairing POST")
        } catch {
            guard case WorkerError.submissionUnconfirmed=error else{return XCTFail(error.localizedDescription)}
        }
        XCTAssertLessThan(start.duration(to:.now),.seconds(3))
        XCTAssertEqual(requests.value,1)
        do {
            _=try await worker.derivePairingKeys(client:Data(count:16),server:Data(count:16),key:"dummy",deadline:Date().addingTimeInterval(10),report:{_ in})
            XCTFail("Expected cooldown before second POST")
        } catch {XCTAssertTrue(error.localizedDescription.contains("unconfirmed"))}
        XCTAssertEqual(requests.value,1)
    }

    func testAdaptiveDownloadQueueExtendsAcceptedJobWithoutNewPOST()async throws {
        let posts=RequestCounter(),polls=RequestCounter()
        let (worker,host)=client {request in
            switch request.url?.path {
            case "/api/v1/jobs":
                XCTAssertEqual(request.httpMethod,"POST")
                posts.add()
                return (201,[:],Data(#"{"job_id":"busy-pair","job_token":"pair-token"}"#.utf8))
            case "/api/v1/jobs/busy-pair":
                XCTAssertEqual(request.httpMethod,"GET")
                XCTAssertEqual(request.value(forHTTPHeaderField:"X-Job-Token"),"pair-token")
                polls.add()
                if polls.value==1 {
                    return (200,[:],Data(#"{"status":"queued","queue_position":55,"queue_total":80}"#.utf8))
                }
                return (200,[:],Data(#"{"status":"done"}"#.utf8))
            case "/api/v1/jobs/busy-pair/result":
                XCTAssertEqual(request.httpMethod,"GET")
                XCTAssertEqual(request.value(forHTTPHeaderField:"X-Job-Token"),"pair-token")
                return (200,[:],Data(#"{"key1":"00000000000000000000000000000000","key2":"11111111111111111111111111111111","nonce1":"22222222","nonce2":"33333333"}"#.utf8))
            default:
                XCTFail("Unexpected request")
                return nil
            }
        }
        defer{ContractURLProtocol.set(host,nil)}
        // The original one-second limit cannot accommodate even one poll delay.
        let result=try await worker.derivePairingKeys(client:Data(count:16),server:Data(count:16),key:"dummy",deadline:Date().addingTimeInterval(1),adaptiveDownloadQueue:true,report:{_ in})
        XCTAssertEqual(result.receiveKey,Data(count:16))
        XCTAssertEqual(posts.value,1)
        XCTAssertEqual(polls.value,2)
    }

    func testQueuedPairingPollsSameAcceptedJobWithoutResubmission()async throws {
        let posts=RequestCounter(),polls=RequestCounter()
        let (worker,host)=client {request in
            switch request.url?.path {
            case "/api/v1/jobs":
                XCTAssertEqual(request.httpMethod,"POST")
                posts.add()
                return (201,[:],Data(#"{"job_id":"queued-pair","job_token":"pair-token"}"#.utf8))
            case "/api/v1/jobs/queued-pair":
                XCTAssertEqual(request.httpMethod,"GET")
                XCTAssertEqual(request.value(forHTTPHeaderField:"X-Job-Token"),"pair-token")
                polls.add()
                let status=polls.value==1 ? "queued" : polls.value==2 ? "running" : "done"
                return (200,[:],Data("{\"status\":\"\(status)\"}".utf8))
            case "/api/v1/jobs/queued-pair/result":
                XCTAssertEqual(request.httpMethod,"GET")
                XCTAssertEqual(request.value(forHTTPHeaderField:"X-Job-Token"),"pair-token")
                return (200,[:],Data(#"{"key1":"00000000000000000000000000000000","key2":"11111111111111111111111111111111","nonce1":"22222222","nonce2":"33333333"}"#.utf8))
            default:
                XCTFail("Unexpected request")
                return nil
            }
        }
        defer{ContractURLProtocol.set(host,nil)}
        let result=try await worker.derivePairingKeys(client:Data(count:16),server:Data(count:16),key:"dummy",deadline:Date().addingTimeInterval(10),report:{_ in})
        XCTAssertEqual(result.receiveKey,Data(count:16))
        XCTAssertEqual(posts.value,1)
        XCTAssertEqual(polls.value,3)
    }

    func testActivePairingResultExpiresWithAcceptedJobAndToken()async {
        let requests=RequestCounter()
        let (worker,host)=client {request in
            requests.add()
            switch request.url?.path {
            case "/api/v1/jobs":
                return (201,[:],Data(#"{"job_id":"known-job","job_token":"known-token"}"#.utf8))
            case "/api/v1/jobs/known-job":
                return (200,[:],Data(#"{"status":"done"}"#.utf8))
            case "/api/v1/jobs/known-job/result":
                XCTAssertEqual(request.value(forHTTPHeaderField:"X-Job-Token"),"known-token")
                XCTAssertLessThanOrEqual(request.timeoutInterval,1)
                return (-1,[:],Data())
            default:
                XCTFail("Unexpected request")
                return nil
            }
        }
        defer{ContractURLProtocol.set(host,nil)}
        let start=ContinuousClock.now
        do {
            _=try await worker.derivePairingKeys(client:Data(count:16),server:Data(count:16),key:"dummy",deadline:Date().addingTimeInterval(1),report:{_ in})
            XCTFail("Expected pairing result timeout")
        } catch let failure as WorkerPairingJobInterrupted {
            XCTAssertEqual(failure.job,Job(job_id:"known-job",job_token:"known-token"))
            XCTAssertFalse(failure.localizedDescription.contains("known-token"))
            XCTAssertFalse(failure.localizedDescription.contains("can be resumed"))
            XCTAssertTrue(failure.localizedDescription.contains("connection must be reopened"))
        } catch {XCTFail(error.localizedDescription)}
        XCTAssertLessThan(start.duration(to:.now),.seconds(3))
        XCTAssertEqual(requests.value,3)
    }

    func testActiveSaveStatusExpiresAndCanResumeWithSameJob()async {
        await assertSaveRequestDeadline(finishStatus:false)
    }

    #if !os(Linux)
    // FoundationNetworking does not support download tasks with this URLProtocol fixture.
    func testActiveSaveDownloadExpiresWithoutPublishingPartialFile()async {
        await assertSaveRequestDeadline(finishStatus:true)
    }
    #endif

    private func assertSaveRequestDeadline(finishStatus:Bool)async {
        let statusRequests=RequestCounter(),resultRequests=RequestCounter()
        let (worker,host)=client {request in
            XCTAssertEqual(request.httpMethod,"GET")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Job-Token"),"token")
            XCTAssertLessThanOrEqual(request.timeoutInterval,1)
            switch request.url?.path {
            case "/api/v1/jobs/accepted":
                statusRequests.add()
                return finishStatus ? (200,[:],Data(#"{"status":"done"}"#.utf8)) : (-1,[:],Data())
            case "/api/v1/jobs/accepted/result":
                resultRequests.add()
                return (-1,[:],Data())
            default:
                XCTFail("Unexpected request")
                return nil
            }
        }
        defer{ContractURLProtocol.set(host,nil)}
        let job=Job(job_id:"accepted",job_token:"token")
        let destination=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:destination)}
        for _ in 0..<2 {
            let start=ContinuousClock.now
            do {
                try await worker.finishToFile(job:job,key:"dummy",destination:destination,deadline:start.advanced(by:.seconds(1)),report:{_ in})
                XCTFail("Expected save request timeout")
            } catch {
                guard case WorkerError.expired=error else{return XCTFail(error.localizedDescription)}
            }
            XCTAssertLessThan(start.duration(to:.now),.seconds(3))
            XCTAssertFalse(FileManager.default.fileExists(atPath:destination.path))
        }
        XCTAssertEqual(statusRequests.value,2)
        XCTAssertEqual(resultRequests.value,finishStatus ? 2 : 0)
    }

    func testOversizedJSONWithoutContentLengthStopsDuringReceipt()async {
        let (worker,host)=client{_ in (200,[:],Data(count:65537))}
        defer{ContractURLProtocol.set(host,nil)}
        do {try await worker.testConnection();XCTFail("Expected a bounded response")}
        catch {XCTAssertTrue(error.localizedDescription.contains("size limit"))}
        XCTAssertFalse(WorkerJSONReply.fits(received:0,incoming:0,expected:65537,limit:65536))
    }

    func testInterruptedChunkDoesNotReplayOrFinalize()async throws {
        let chunks=RequestCounter()
        let (worker,host)=client { request in
            switch request.url?.path {
            case "/api/upload/init":
                return (200,[:],Data(#"{"upload_id":"550e8400-e29b-41d4-a716-446655440000"}"#.utf8))
            case "/api/upload/550e8400-e29b-41d4-a716-446655440000/chunk/0":
                chunks.add()
                return nil
            default:
                XCTFail("Unexpected request after interrupted chunk")
                return nil
            }
        }
        defer{ContractURLProtocol.set(host,nil)}
        let source=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertTrue(FileManager.default.createFile(atPath:source.path,contents:nil))
        defer{try? FileManager.default.removeItem(at:source)}
        let handle=try FileHandle(forWritingTo:source)
        try handle.truncate(atOffset:UInt64(WorkerClient.maxInput+1))
        try handle.close()
        do {_=try await worker.submit(operation:.decrypt,account:"",file:source,key:"dummy");XCTFail("Expected incomplete upload")}
        catch {XCTAssertTrue(error.localizedDescription.contains("No job was submitted"))}
        XCTAssertEqual(chunks.value,1)
    }

    func testAmbiguousPPRPostIsSentOnce()async {
        let posts=RequestCounter()
        let (worker,host)=client { request in
            posts.add()
            XCTAssertEqual(request.httpMethod,"POST")
            return (201,[:],Data(#"{"job_token":"no-id"}"#.utf8))
        }
        defer{ContractURLProtocol.set(host,nil)}
        do {
            _=try await worker.derivePairingKeys(client:Data(count:16),server:Data(count:16),key:"dummy",deadline:Date().addingTimeInterval(10),report:{_ in})
            XCTFail("Expected an unconfirmed submission")
        } catch {
            if case WorkerError.submissionUnconfirmed=error {} else {XCTFail("Unexpected error: "+error.localizedDescription)}
        }
            XCTAssertEqual(posts.value,1)
    }

    func testPPRRateLimitProtectsSaveSubmissionOnSameOrigin()async {
        let posts=RequestCounter()
        let (worker,host)=client { request in
            posts.add()
            XCTAssertEqual(request.url?.path,"/api/v1/jobs")
            return (429,["Retry-After":"60"],Data())
        }
        defer{ContractURLProtocol.set(host,nil)}
        do {
            _=try await worker.derivePairingKeys(client:Data(count:16),server:Data(count:16),key:"dummy",deadline:Date().addingTimeInterval(10),report:{_ in})
            XCTFail("Expected rate limit")
        } catch {XCTAssertTrue(error is WorkerSubmissionRateLimit)}
        do {
            _=try await worker.submit(operation:.decrypt,account:"",file:FileManager.default.temporaryDirectory,key:"dummy")
            XCTFail("Expected shared cooldown before save preparation")
        } catch {XCTAssertTrue(error is WorkerSubmissionRateLimit)}
        XCTAssertEqual(posts.value,1)
    }

    func testHostedLogKeepsFilenameButNeverCredentials()async {
        let history=HostedJobLogHistory()
        let logs=try! JSONDecoder().decode([HostedJobLog].self,from:Data(#"[{"msg":"Decrypting sdimg_slot01 (1/8)"},{"msg":"worker_key=worker-secret job_token=job-secret installation_id=installation-secret"},{"msg":"Bearer abc.def"}]"#.utf8))
        let lines=await history.additions(for:Job(job_id:"job-id",job_token:"job-secret"),workerKey:"worker-secret",installationID:"installation-secret",entries:logs,localDisplay:true)
        XCTAssertEqual(lines.first,"Decrypting sdimg_slot01 (1/8)")
        let joined=lines.joined(separator:" ")
        XCTAssertFalse(joined.contains("worker-secret"))
        XCTAssertFalse(joined.contains("job-secret"))
        XCTAssertFalse(joined.contains("installation-secret"))
        XCTAssertFalse(joined.contains("abc.def"))
        let repeated=await history.additions(for:Job(job_id:"job-id",job_token:"job-secret"),workerKey:"worker-secret",installationID:"installation-secret",entries:logs,localDisplay:true)
        XCTAssertTrue(repeated.isEmpty)
        let reportHistory=HostedJobLogHistory()
        let report=await reportHistory.additions(for:Job(job_id:"job-id",job_token:"job-secret"),workerKey:"worker-secret",installationID:"installation-secret",entries:logs)
        XCTAssertEqual(report.first,"Decrypting [hidden] (1/8)")
        XCTAssertFalse(report.joined(separator:" ").contains("worker-secret"))
        XCTAssertFalse(report.joined(separator:" ").contains("job-secret"))
        XCTAssertFalse(report.joined(separator:" ").contains("installation-secret"))
        XCTAssertFalse(report.joined(separator:" ").contains("abc.def"))
    }
    func testHostedPollingDeliversOnlyNewLogsIncludingTerminalFailure()async {
        let polls=RequestCounter(),live=RequestCounter(),terminal=RequestCounter()
        let (worker,host)=client {request in
            XCTAssertEqual(request.httpMethod,"GET")
            XCTAssertEqual(request.url?.path,"/api/v1/jobs/save-job")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-Job-Token"),"save-token")
            polls.add()
            if polls.value==1 {
                return (200,[:],Data(#"{"status":"running","logs":[{"msg":"Mounting save"}]}"#.utf8))
            }
            return (200,[:],Data(#"{"status":"failed","error":"Worker failed","logs":[{"msg":"Mounting save"},{"msg":"Failed to mount save"}]}"#.utf8))
        }
        defer{ContractURLProtocol.set(host,nil)}
        do {
            try await worker.finishToFile(job:Job(job_id:"save-job",job_token:"save-token"),key:"worker-key",
                                          destination:FileManager.default.temporaryDirectory,
                                          deadline:ContinuousClock.now.advanced(by:.seconds(8)),onJobLogs:{lines,running in
                if running {XCTAssertEqual(lines,["Mounting save"]);live.add()}
                else {XCTAssertEqual(lines,["Failed to mount save"]);terminal.add()}
            },report:{_ in})
            XCTFail("Expected terminal worker failure")
        } catch {XCTAssertTrue(error is WorkerJobFailed)}
        XCTAssertEqual(polls.value,2)
        XCTAssertEqual(live.value,1)
        XCTAssertEqual(terminal.value,1)
    }

    func testAdaptiveSavePollingResetsOnProgress()throws {
        func status(_ json:String)throws->JobStatus {try JSONDecoder().decode(JobStatus.self,from:Data(json.utf8))}
        let queued=try status(#"{"status":"queued","queue_position":3,"queue_total":4}"#)
        let moved=try status(#"{"status":"queued","queue_position":2,"queue_total":4}"#)
        let running=try status(#"{"status":"running"}"#)
        var policy=WorkerSavePoll()
        XCTAssertEqual((0...4).map{_ in policy.delay(status:queued)},[2,4,8,10,10])
        XCTAssertEqual(policy.delay(status:moved),2)
        XCTAssertEqual(policy.delay(status:running),2)
    }
}
