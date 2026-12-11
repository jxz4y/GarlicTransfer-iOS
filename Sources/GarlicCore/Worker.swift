import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum WorkerError: Error, LocalizedError {
    case invalid(String), http(Int, String), ambiguousSubmission, submissionUnconfirmed(String), expired
    public var errorDescription: String? {
        switch self {
        case .invalid(let reason): return reason
        case .http(let code, let reason): return "GarlicSaves HTTP \(code): \(reason)"
        case .ambiguousSubmission: return "Job submission could not be confirmed. Check the GarlicSaves dashboard before retrying, the server may have accepted it."
        case .submissionUnconfirmed(let detail): return "Job submission unconfirmed (\(detail)). Check GarlicSaves dashboard before retrying."
        case .expired: return "Operation timed out. A known job can be resumed without submitting it again."
        }
    }
}
/// A terminal failure explicitly reported by the worker, not a transport or result download error.
public struct WorkerJobFailed: LocalizedError, Sendable {
    public let reason:String
    public init(_ reason:String) {self.reason=reason}
    public var errorDescription:String? {reason}
}
/// A failed handshake can retain the remote job reference without exposing its token in messages.
public struct WorkerPairingJobInterrupted:LocalizedError,Sendable {
    public let job:Job
    public let reason:String
    public let authorizationRelated:Bool
    public init(job:Job,reason:String,authorizationRelated:Bool=false) {
        self.job=job;self.reason=reason;self.authorizationRelated=authorizationRelated
    }
    public var errorDescription:String? {"Pairing job was accepted. "+reason}
}
public enum Operation: String, Codable, CaseIterable, Sendable { case decrypt, encrypt, resign }
public struct Job: Codable, Hashable, Sendable {
    public let job_id: String
    public let job_token: String?
    public init(job_id: String, job_token: String?) { self.job_id = job_id; self.job_token = job_token }
}
public struct DeviceCode: Decodable, Sendable {
    public let device_code: String
    public let user_code: String
    public let verification_uri: URL
    public let expires_in: Int?
    public let interval: Int?
    var receivedAt=Date()
    private enum CodingKeys:String,CodingKey {case device_code,user_code,verification_uri,expires_in,interval}
}
public struct Credentials: Codable, Sendable {
    public let worker_key: String
    public let installation_id: String
    public let username: String?
    // Optional account metadata; older servers and stored credentials remain compatible.
    public let supporter:Bool?
    public let supporter_until:String?
    public init(worker_key:String,installation_id:String,username:String?,supporter:Bool?=nil,supporter_until:String?=nil) {
        self.worker_key=worker_key;self.installation_id=installation_id;self.username=username
        self.supporter=supporter;self.supporter_until=supporter_until
    }
    public func activePriority(at now:Date=Date())->Bool {
        guard supporter==true,let expiration=supporter_until,!installation_id.isEmpty else{return false}
        let formatter=ISO8601DateFormatter()
        let date=formatter.date(from:expiration) ?? {
            formatter.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
            return formatter.date(from:expiration)
        }()
        return date.map{$0>now} ?? false
    }
}
public struct JobStatus: Decodable, Sendable {
    public let status: String
    public let queue_position: Int?
    public let queue_total: Int?
    public let error: String?
    let logs:[HostedJobLog]

    private enum CodingKeys:String,CodingKey {case status,queue_position,queue_total,error,logs}

    public init(from decoder:Decoder)throws {
        let values=try decoder.container(keyedBy:CodingKeys.self)
        status=try values.decode(String.self,forKey:.status)
        queue_position=try values.decodeIfPresent(Int.self,forKey:.queue_position)
        queue_total=try values.decodeIfPresent(Int.self,forKey:.queue_total)
        error=try values.decodeIfPresent(String.self,forKey:.error)
        logs=(try? values.decode([HostedJobLog].self,forKey:.logs)) ?? []
    }

    /// Running jobs may still carry queue counters of zero. Only show a
    /// position for a genuinely queued job with a meaningful positive total.
    public var progressLabel:String {
        if status=="running" {return "Processing…"}
        if status=="queued" {
            if let position=queue_position,let total=queue_total,position>0,total>=position {
                return "Queued \(position) of \(total)"
            }
            return "Queued · waiting for worker"
        }
        return status
    }
}
/// Extend a hosted download's original key deadline only on valid queued
/// status. Extensions are absolute, never rolling, and never shorten a wait.
struct DownloadOracleQueueWindow {
    let base:ContinuousClock.Instant
    private(set) var extensionSeconds:Int=0
    var deadline:ContinuousClock.Instant {base.advanced(by:.seconds(extensionSeconds))}

    mutating func observe(_ status:JobStatus)->Bool {
        guard status.status=="queued",let position=status.queue_position,
              let total=status.queue_total,position>0,total>=position else{return false}
        let extra=position>=50 ? 600 : position>=25 ? 300 : 0
        guard extra>extensionSeconds else{return false}
        extensionSeconds=extra
        return true
    }
}
public enum RetryPolicy {
    public static func recoverable(_ status: Int) -> Bool { [408,429,500,502,503,504,520,521,522,523,524].contains(status) }
    public static func delay(attempt: Int, retryAfter: String?, now: Date = Date()) -> TimeInterval {
        if let raw = retryAfter {
            let value=raw.trimmingCharacters(in:.whitespaces)
            if !value.isEmpty,value.utf8.allSatisfy({(48...57).contains($0)}) {
                let seconds=Double(value) ?? .infinity
                return max(1,seconds.isFinite ? seconds : .greatestFiniteMagnitude)
            }
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = f.date(from: raw) { return max(1, date.timeIntervalSince(now)) }
        }
        return min(30, pow(2, Double(max(0, min(attempt, 8)))))
    }
}
struct WorkerRetryDeferred:LocalizedError {
    var errorDescription:String? {"GarlicSaves requested a longer cooldown. Wait before resuming. Accepted jobs are preserved."}
}

extension RetryPolicy {
    public static let maxActiveWait:TimeInterval=120

    static func activeWait(until eligible:Date,deadline:Date,now:Date=Date())throws->TimeInterval {
        let seconds=max(0,eligible.timeIntervalSince(now))
        guard seconds<=maxActiveWait,eligible<deadline else{throw WorkerRetryDeferred()}
        return seconds
    }
}

private actor WorkerRetryCooldowns {
    private var dates:[URL:Date]=[:]

    func deferUntil(_ date:Date,for url:URL?) {
        dates=dates.filter{$0.value>Date()}
        if let url {dates[url]=max(dates[url] ?? .distantPast,date)}
    }

    func eligible(for url:URL?) -> Date {
        guard let url,let date=dates[url] else{return .distantPast}
        if date<=Date() {dates[url]=nil}
        return date
    }
}

public enum AccountID {
    /// Limit typed or pasted text without changing byte order or filtering
    /// invalid hexadecimal characters. Existing validation still applies.
    public static func limitedInput(_ value:String)->String {String(value.prefix(16))}
    public static func valid(_ value: String) -> Bool { value.utf8.count == 16 && value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) } }
    public static func reversed(_ value: String) -> String? {
        guard valid(value) else { return nil }; let bytes = Array(value.lowercased())
        return stride(from: 14, through: 0, by: -2).map { String(bytes[$0...($0+1)]) }.joined()
    }
}
public struct ConsoleInfo: Equatable, Sendable {
    public let name: String, hostID: String, firmware: String

    /// Discovery does not report whether the owner renamed the console.
    /// Treat the known PS5-number default pattern as generated, not verified.
    public static func privacyDisplayName(_ name:String,enabled:Bool)->String {
        guard enabled else{return name}
        let trimmed=name.trimmingCharacters(in:.whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.range(of:#"^PS5(?:[-_ ]*[0-9]+)?$"#,options:[.regularExpression,.caseInsensitive]) != nil {
            return "PS5"
        }
        return name
    }
    // Desktop and mobile source servers intentionally advertise host-type
    // PS5 for the console's receiver. They are not physical consoles.
    public static func isTransferSource(hostID:String,name:String = "")->Bool {
        let normalizedID=hostID.lowercased().filter{$0.isHexDigit}
        let normalizedName=name.lowercased().filter{$0.isLetter || $0.isNumber}
        return normalizedID=="020000000001" || normalizedName.contains("garlictransfer")
    }
    public static func parse(_ text: String) -> ConsoleInfo? {
        guard text.hasPrefix("HTTP/1.1") else { return nil }
        var fields: [String:String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2 { fields[String(pair[0]).lowercased().trimmingCharacters(in: .whitespaces)] = String(pair[1]).trimmingCharacters(in: .whitespaces) }
        }
        guard fields["host-type"] == "PS5", let id = fields["host-id"], !id.isEmpty else { return nil }
        let name=fields["host-name"] ?? "PS5"
        guard !isTransferSource(hostID:id,name:name) else{return nil}
        return ConsoleInfo(name:name,hostID:id,firmware:fields["system-version"] ?? "unknown")
    }
}
private final class WorkerSessionDelegate: NSObject, URLSessionDownloadDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private let lock=NSLock()
    private var replies:[Int:WorkerJSONReply]=[:]

    func receive(_ request:URLRequest,file:URL?,session:URLSession,limit:Int)async throws->(Data,HTTPURLResponse) {
        let cancellation=WorkerRequestCancellation()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let task:URLSessionDataTask
                    if let file {task=session.uploadTask(with:request,fromFile:file)}
                    else {task=session.dataTask(with:request)}
                    lock.withLock {replies[task.taskIdentifier]=WorkerJSONReply(limit:limit,completion:continuation)}
                    cancellation.start(task)
                }
            } onCancel: {cancellation.cancel()}
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive response:URLResponse,completionHandler:@escaping @Sendable(URLSession.ResponseDisposition)->Void) {
        let allowed=lock.withLock {
            guard let reply=replies[dataTask.taskIdentifier],let http=response as? HTTPURLResponse else{return false}
            reply.response=http
            if !WorkerJSONReply.fits(received:0,incoming:0,expected:http.expectedContentLength,limit:reply.limit) {
                reply.failure=WorkerError.invalid("GarlicSaves JSON response exceeds the size limit.")
                return false
            }
            return true
        }
        completionHandler(allowed ? .allow : .cancel)
    }

    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data) {
        let allowed=lock.withLock {
            guard let reply=replies[dataTask.taskIdentifier],reply.failure==nil else{return false}
            guard WorkerJSONReply.fits(received:reply.bytes.count,incoming:data.count,expected:-1,limit:reply.limit) else {
                reply.failure=WorkerError.invalid("GarlicSaves JSON response exceeds the size limit.")
                return false
            }
            reply.bytes.append(data)
            return true
        }
        if !allowed {dataTask.cancel()}
    }

    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:Error?) {
        guard let reply=lock.withLock({replies.removeValue(forKey:task.taskIdentifier)}) else{return}
        if let error=reply.failure ?? error {reply.completion.resume(throwing:error)}
        else if let http=reply.response {reply.completion.resume(returning:(reply.bytes,http))}
        else {reply.completion.resume(throwing:WorkerError.invalid("Missing HTTP response"))}
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didFinishDownloadingTo location:URL) {}
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didWriteData bytesWritten:Int64,totalBytesWritten:Int64,totalBytesExpectedToWrite:Int64) {
        if !WorkerClient.resultFitsLimit(written:totalBytesWritten,expected:totalBytesExpectedToWrite) {downloadTask.cancel()}
    }
}
public final class WorkerClient: @unchecked Sendable {
    private let session: URLSession
    private let delegate=WorkerSessionDelegate()
    private let cooldowns=WorkerRetryCooldowns()
    private let jobLogs=HostedJobLogHistory()
    private let origin:URL
    private let installationCredential:Credentials?
    private let localDeriver:(@Sendable (Data,Data,Date) async throws -> DerivedKeys)?
    // The original single-request and local-worker safety ceiling.
    public static let maxInput = 80 * 1024 * 1024
    // File-backed hosted imports, exports and results share this client-side
    // ceiling. The server may reject a smaller input. Keep chunk sizes and
    // local worker / native transfer ceilings independent.
    public static let maxRemoteInput = 1024 * 1024 * 1024
    static let jobStatusLimit=1024*1024
    public static let chunkSize = 10 * 1024 * 1024
    static func resultFitsLimit(written:Int64,expected:Int64)->Bool {
        written<=Int64(maxRemoteInput) && expected<=Int64(maxRemoteInput)
    }
    public convenience init(origin:URL=OnlineNetworkSettings.defaultOrigin,proxy:OnlineNetworkSettings.Proxy?=nil,credentials:Credentials?=nil,localDeriver:(@Sendable (Data,Data,Date) async throws -> DerivedKeys)?=nil) {
        self.init(origin:origin,proxy:proxy,credentials:credentials,localDeriver:localDeriver,configuration:.ephemeral)
    }
    init(origin:URL,proxy:OnlineNetworkSettings.Proxy?=nil,credentials:Credentials?=nil,localDeriver:(@Sendable (Data,Data,Date) async throws -> DerivedKeys)?=nil,configuration config:URLSessionConfiguration) {
        self.origin=origin;self.installationCredential=credentials;self.localDeriver=localDeriver
        config.timeoutIntervalForRequest = 60; config.timeoutIntervalForResource = 1800; config.httpCookieStorage = nil; config.urlCache = nil
        config.urlCredentialStorage=nil
        OnlineNetworkSettings.apply(proxy,to:config)
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }
    deinit {session.invalidateAndCancel()}
    public func testConnection()async throws {
        var req=request("api/v1/jobs")
        req.timeoutInterval=15
        let (_,http)=try await raw(req)
        guard (200..<300).contains(http.statusCode) || [401,403].contains(http.statusCode) else {
            throw WorkerError.invalid("Server connection returned HTTP \(http.statusCode).")
        }
    }
    static func validInstallationID(_ value:String)->Bool {
        !value.isEmpty && value.utf8.count<=512 && value.utf8.allSatisfy{(33...126).contains($0)}
    }
    func request(_ path: String, method: String = "GET", key: String? = nil, token: String? = nil, replacement:Credentials?=nil) -> URLRequest {
        var req = URLRequest(url: origin.appendingPathComponent(path)); req.httpMethod = method
        if let key {
            req.setValue(key, forHTTPHeaderField: "X-Worker-Key")
            let identity=replacement ?? installationCredential
            // Never attach another installation's ID to a different key.
            if let identity,identity.worker_key==key,Self.validInstallationID(identity.installation_id) {
                req.setValue(identity.installation_id,forHTTPHeaderField:"X-Installation-Id")
            }
        }
        if let token {req.setValue(token,forHTTPHeaderField:"X-Job-Token")}
        return req
    }
    private func jsonPost(_ path: String, fields: [String:String]) throws -> URLRequest {
        var req = request(path, method: "POST"); req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = try JSONSerialization.data(withJSONObject: fields); return req
    }
    private func raw(_ req:URLRequest,limit:Int=65536,file:URL?=nil)async throws->(Data,HTTPURLResponse) {
        try await delegate.receive(req,file:file,session:session,limit:limit)
    }
    private func beforeDeadline<T:Sendable>(
        _ request:URLRequest, deadline:ContinuousClock.Instant,
        discard:@Sendable (T)->Void={_ in},
        perform:@escaping @Sendable (URLRequest)async throws->T
    )async throws->T {
        try Task.checkCancellation()
        let remaining=ContinuousClock.now.duration(to:deadline)
        guard remaining > .zero else{throw WorkerError.expired}
        let components=remaining.components
        var bounded=request
        bounded.timeoutInterval=min(request.timeoutInterval,Double(components.seconds)+Double(components.attoseconds)/1e18)
        let boundedRequest=bounded
        return try await withThrowingTaskGroup(of:T.self) {group in
            group.addTask {
                try Task.checkCancellation()
                guard ContinuousClock.now<deadline else{throw WorkerError.expired}
                return try await perform(boundedRequest)
            }
            group.addTask {
                try await Task.sleep(until:deadline,clock:.continuous)
                throw WorkerError.expired
            }
            do {
                guard let result=try await group.next() else{throw CancellationError()}
                group.cancelAll()
                if Task.isCancelled {discard(result);throw CancellationError()}
                return result
            } catch {
                group.cancelAll()
                // A download that completes during cancellation still owns a temp file.
                while let result=await group.nextResult() {
                    if case .success(let value)=result {discard(value)}
                }
                throw error
            }
        }
    }

    private func check(_ data: Data, _ http: HTTPURLResponse, known:[String]=[]) throws {
        guard (200..<300).contains(http.statusCode) else {
            let decoded = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any]
            if http.statusCode==403,decoded?["code"] as? String == "key_in_use" {
                throw WorkerError.http(403,GarlicSavesAuthorizationState.installationMismatchMessage)
            }
            let reason = (decoded?["error"] as? String).map { String(redactedServerText($0,known:known).prefix(180)) } ?? "Server request failed"
            throw WorkerError.http(http.statusCode, reason)
        }
    }
    private func redactedServerText(_ message:String,known:[String])->String {
        PrivacyText.redact(PrivacyText.redactCredentials(message,known:known+[installationCredential?.installation_id ?? ""]))
    }
    public func accountStatus(key:String,replacement:Credentials?=nil) async throws -> GarlicSavesAccount {
        try await accountStatus(key:key,replacement:replacement,deadline:ContinuousClock.now.advanced(by:.seconds(12)))
    }
    func accountStatus(key:String,replacement:Credentials?=nil,deadline:ContinuousClock.Instant) async throws -> GarlicSavesAccount {
        guard !key.isEmpty else{throw WorkerError.invalid("Authorize GarlicSaves first")}
        var req=request("api/v1/account",key:key,replacement:replacement)
        req.timeoutInterval=12
        req.setValue("application/json",forHTTPHeaderField:"Accept")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data,http):(Data,HTTPURLResponse)
        do {
            (data,http)=try await beforeDeadline(req,deadline:deadline) { [self] in
                try await raw($0)
            }
        } catch WorkerError.expired {
            throw URLError(.timedOut)
        }
        // Never log the response body or worker key.
        guard (200..<300).contains(http.statusCode) else {
            throw WorkerError.http(http.statusCode,"Account status unavailable")
        }
        guard data.count<=65536 else{throw WorkerError.invalid("Invalid GarlicSaves account response")}
        let result=try JSONDecoder().decode(GarlicSavesAccount.self,from:data)
        guard !result.username.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              result.username.utf8.count<=512,
              result.supporter_until==nil || GarlicSavesAccount.date(result.supporter_until) != nil,
              result.next_renewal==nil || GarlicSavesAccount.date(result.next_renewal) != nil else {
            throw WorkerError.invalid("Invalid GarlicSaves account response")
        }
        return result
    }
    public func authorize() async throws -> DeviceCode {
        try await authorize(deadline:ContinuousClock.now.advanced(by:.seconds(15)))
    }

    func authorize(deadline:ContinuousClock.Instant) async throws -> DeviceCode {
        try Task.checkCancellation()
        try await WorkerAPILimits.shared.reserveDeviceCode(origin:origin)
        let requested=Date()
        let request=try jsonPost("api/v1/device/code",fields:["name":"GarlicTransfer iOS"])
        let data:Data,http:HTTPURLResponse
        do {
            (data,http)=try await beforeDeadline(request,deadline:deadline) { [self] in try await raw($0) }
        } catch WorkerError.expired {
            throw WorkerError.invalid("Authorization request timed out. Check your connection and request a new code.")
        } catch let error as URLError where error.code == .timedOut {
            throw WorkerError.invalid("Authorization request timed out. Check your connection and request a new code.")
        }
        if http.statusCode==429 {
            await WorkerAPILimits.shared.throttleDeviceCode(origin:origin,retryAfter:http.value(forHTTPHeaderField:"Retry-After"))
            throw DeviceAuthorizationError.requestLimit
        }
        if http.statusCode==404 && origin != OnlineNetworkSettings.defaultOrigin {
            throw DeviceAuthorizationError.customCodeEndpointNotFound
        }
        if http.statusCode != 200 && http.statusCode != 201 {
            _=try WorkerAuthorizationPolicy.poll(status:http.statusCode,interval:3,retryAfter:nil)
            throw DeviceAuthorizationError.unexpectedStatus(http.statusCode)
        }
        var code=try JSONDecoder().decode(DeviceCode.self,from:data)
        code.receivedAt=requested
        guard OnlineNetworkSettings.sameOrigin(code.verification_uri,origin),code.verification_uri.user==nil,
              code.verification_uri.password==nil,!code.device_code.isEmpty,code.device_code.utf8.count<=4096,
              !code.user_code.isEmpty,code.user_code.utf8.count<=512 else{throw WorkerError.invalid("Invalid authorization link or code")}
        return code
    }

    public func waitForAuthorization(_ code:DeviceCode)async throws->Credentials {
        let deadline=code.receivedAt.addingTimeInterval(TimeInterval(min(600,code.expires_in ?? 600)))
        let interval=TimeInterval(max(3,code.interval ?? 3))
        var wait=interval
        while true {
            try Task.checkCancellation()
            let next=try WorkerAuthorizationPolicy.nextPoll(now:Date(),wait:wait,deadline:deadline)
            try await Task.sleep(for:.seconds(max(0,next.timeIntervalSinceNow)))
            try Task.checkCancellation()
            let remaining=deadline.timeIntervalSinceNow
            guard remaining>0 else{throw DeviceAuthorizationError.expiredCode}
            var request=try jsonPost("api/v1/device/token",fields:["device_code":code.device_code])
            request.timeoutInterval=min(remaining,15)
            let pollRequest=request
            let (data,http)=try await withThrowingTaskGroup(of:(Data,HTTPURLResponse).self) {group in
                group.addTask {try await self.raw(pollRequest)}
                group.addTask {
                    try await Task.sleep(for:.seconds(remaining))
                    throw DeviceAuthorizationError.expiredCode
                }
                defer{group.cancelAll()}
                guard let result=try await group.next() else{throw CancellationError()}
                return result
            }
            guard Date()<deadline else{throw DeviceAuthorizationError.expiredCode}
            if http.statusCode==404 && origin != OnlineNetworkSettings.defaultOrigin {
                throw DeviceAuthorizationError.customTokenEndpointNotFound
            }
            switch try WorkerAuthorizationPolicy.poll(status:http.statusCode,interval:interval,retryAfter:http.value(forHTTPHeaderField:"Retry-After")) {
            case .wait(let delay):wait=delay
            case .authorized:
                let credentials=try JSONDecoder().decode(Credentials.self,from:data)
                guard !credentials.worker_key.isEmpty,credentials.worker_key.utf8.count<=4096,
                      credentials.worker_key.utf8.allSatisfy({(33...126).contains($0)}),
                      Self.validInstallationID(credentials.installation_id) else {
                    throw WorkerError.invalid("Missing or invalid authorization credentials")
                }
                try Task.checkCancellation()
                return credentials
            }
        }
    }

    /// A missing job is not a confirmed failure. A newly approved installation
    /// can be restored for the same account while its inaccessible jobs remain
    /// recorded and require explicit recovery. Other errors still fail closed.
    @discardableResult public func verifyReplacement(_ replacement:Credentials,previous:Credentials?,jobs:[Job],hasBoundWork:Bool,hasUnidentifiedWork:Bool,allowMissingJobs:Bool=false)async throws->Set<Job> {
        guard try WorkerReauthorization.requiresJobVerification(previous:previous,replacement:replacement,
            hasBoundWork:hasBoundWork || !jobs.isEmpty,hasUnidentifiedWork:hasUnidentifiedWork) else{return []}
        var verified=Set<Job>(),missing=Set<Job>()
        for job in jobs where verified.insert(job).inserted {
            do {try await verifyAccess(to:job,key:replacement.worker_key,replacement:replacement)}
            catch WorkerError.http(let status,let reason) where allowMissingJobs && !hasUnidentifiedWork &&
                (status==404 || (status==403 && previous?.installation_id != replacement.installation_id &&
                    reason != GarlicSavesAuthorizationState.installationMismatchMessage)) {
                // A revoked installation's job may be hidden or forbidden
                // under a newly approved installation. Keep its ID for review.
                missing.insert(job)
            }
        }
        if !missing.isEmpty {
            let account=try await accountStatus(key:replacement.worker_key,replacement:replacement)
            guard account.username==replacement.username else {
                throw WorkerError.invalid("Use the original GarlicSaves account to protect the current queue.")
            }
        }
        return missing
    }

    public func verifyAccess(to job:Job,key:String,replacement:Credentials?=nil)async throws {
        var request=try jobRequest(job,key:key,replacement:replacement)
        request.timeoutInterval=15
        let deadline=ContinuousClock.now.advanced(by:.seconds(15))
        let (data,http)=try await beforeDeadline(request,deadline:deadline) { [self] in
            try await raw($0,limit:Self.jobStatusLimit)
        }
        try check(data,http,known:[key,job.job_id,job.job_token ?? "",replacement?.installation_id ?? ""])
        let state=try JSONDecoder().decode(JobStatus.self,from:data)
        guard ["queued","running","done","failed"].contains(state.status) else{throw WorkerError.invalid("Could not verify access to an accepted job.")}
    }

    public static func multipart(operation: Operation, account: String, filename: String, input: Data, boundary: String) throws -> Data {
        guard !input.isEmpty, input.count <= maxInput else { throw WorkerError.invalid("Select one nonempty input up to 80 MiB. Use the chunked submission path for larger remote inputs.") }
        if operation != .decrypt && !AccountID.valid(account) { throw WorkerError.invalid("Enter exactly 16 hexadecimal Account ID characters.") }
        var fields = [("operation",operation.rawValue),("platform","ps5")]
        if operation == .decrypt { fields.append(("include_sce_sys","true")) } else { fields.append(("account_id",account.lowercased())) }
        let safeName = filename.replacingOccurrences(of: "[\\\"\\r\\n/\\\\]", with: "_", options: .regularExpression)
        var body = Data(); func add(_ s: String) { body.append(contentsOf: s.utf8) }
        for (name,value) in fields { add("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n") }
        add("--\(boundary)\r\nContent-Disposition: form-data; name=\"files\"; filename=\"\(safeName)\"\r\nContent-Type: application/octet-stream\r\n\r\n"); body.append(input); add("\r\n--\(boundary)--\r\n"); return body
    }
    public func submit(operation: Operation, account: String, file: URL, key: String, report: @escaping @Sendable (String) async -> Void = {_ in}) async throws -> Job {
        try await WorkerAPILimits.shared.checkSubmission(origin:origin)
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0,size <= Self.maxRemoteInput else {throw WorkerError.invalid("Input exceeds the remote save size limit.")}
        guard operation == .decrypt || AccountID.valid(account) else {throw WorkerError.invalid("Enter exactly 16 hexadecimal Account ID characters.")}
        let boundary="GarlicIOS-\(UUID().uuidString)"
        var req=request("api/v1/jobs",method:"POST",key:key)
        req.setValue("multipart/form-data; boundary=\(boundary)",forHTTPHeaderField:"Content-Type")
        var multipartFile:URL?
        defer{if let multipartFile {try? FileManager.default.removeItem(at:multipartFile)}}
        if size>Self.maxInput {
            // Stage chunks before the job creation POST. A staging failure
            // cannot have created a worker job.
            do {
                let uploadID=try await stageChunks(file:file,size:size,key:key,report:report)
                req.httpBody=try Self.chunkedJobBody(operation:operation,account:account,uploadID:uploadID,boundary:boundary)
            } catch {
                if Task.isCancelled {throw WorkerError.invalid("Cancelled before creating a GarlicSaves job.")}
                if GarlicSavesAuthorizationState.isRejection(error) {throw error}
                throw WorkerError.invalid("Save upload preparation failed. No job was submitted. "+error.localizedDescription)
            }
        } else {
            let staged=file.deletingLastPathComponent().appendingPathComponent(".multipart-"+UUID().uuidString)
            do {
                // Queue inputs have a private directory and only one active submission.
                await report("Preparing save upload…")
                try Self.writeMultipart(operation:operation,account:account,file:file,size:size,boundary:boundary,to:staged)
                multipartFile=staged
            } catch {
                if Task.isCancelled {throw WorkerError.invalid("Cancelled before creating a GarlicSaves job.")}
                if GarlicSavesAuthorizationState.isRejection(error) {throw error}
                throw WorkerError.invalid("Save upload preparation failed. No job was submitted. "+error.localizedDescription)
            }
        }
        await report("Submitting to GarlicSaves…")
        // Never automatically repeat a POST whose outcome is unknown.
        let data: Data, http: HTTPURLResponse
        try await WorkerAPILimits.shared.checkSubmission(origin:origin)
        if Task.isCancelled {throw WorkerError.invalid("Cancelled before creating a GarlicSaves job.")}
        do {
            (data,http)=try await raw(req,file:multipartFile)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw WorkerError.submissionUnconfirmed("transport error \((error as NSError).code)")
        }
        if http.statusCode == 429 {throw await WorkerAPILimits.shared.throttleSubmission(origin:origin,retryAfter:http.value(forHTTPHeaderField:"Retry-After"))}
        if http.statusCode >= 500 || http.statusCode == 408 { throw WorkerError.submissionUnconfirmed("HTTP \(http.statusCode)") }
        try check(data,http,known:[key])
        return try Self.decodeCreatedJob(data,status:http.statusCode)
    }
    public static func writeMultipart(operation:Operation,account:String,file:URL,size:Int,boundary:String,to destination:URL)throws {
        guard size>0,size<=maxInput,!file.lastPathComponent.utf8.contains(where:{$0<32 || $0==127}),operation == .decrypt || AccountID.valid(account) else{throw WorkerError.invalid("Invalid multipart save input.")}
        // Generate the exact existing multipart header and footer using a
        // one-byte sentinel; replace only the sentinel with streamed bytes.
        let sample=try multipart(operation:operation,account:account,filename:file.lastPathComponent,input:Data([0]),boundary:boundary)
        guard let marker=sample.firstIndex(of:0) else{throw WorkerError.invalid("Invalid multipart envelope.")}
        try DiskSaveIO.writeNewFile(destination){out in
            try out.write(contentsOf:sample.prefix(upTo:marker))
            try DiskSaveIO.copy(file,to:out,expected:size)
            try out.write(contentsOf:sample.suffix(from:marker+1))
        }
    }
    public static func chunkedJobBody(operation:Operation,account:String,uploadID:String,boundary:String)throws->Data {
        guard UUID(uuidString:uploadID) != nil,uploadID==uploadID.lowercased(),
              operation == .decrypt || AccountID.valid(account) else {throw WorkerError.invalid("Invalid staged upload or account.")}
        var fields=[("operation",operation.rawValue),("platform","ps5"),("upload_ids","[\"\(uploadID)\"]")]
        if operation == .decrypt {fields.append(("include_sce_sys","true"))}
        else {fields.append(("account_id",account.lowercased()))}
        var body=Data()
        for (name,value) in fields {
            body.append(contentsOf:"--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
        }
        body.append(contentsOf:"--\(boundary)--\r\n".utf8)
        return body
    }
    private func stageChunks(file:URL,size:Int,key:String,report:@Sendable (String) async -> Void)async throws->String {
        let filename=file.lastPathComponent
        guard !filename.isEmpty,filename != ".",filename != "..",!filename.contains("/"),!filename.contains("\\"),
              !filename.utf8.contains(where:{$0<32 || $0==127}) else {throw WorkerError.invalid("Invalid save filename.")}
        await report("Preparing save upload…")
        var start=request("api/upload/init",method:"POST",key:key)
        start.setValue("application/json",forHTTPHeaderField:"Content-Type")
        start.httpBody=try JSONSerialization.data(withJSONObject:["filename":filename,"total_size":size,"chunk_size":Self.chunkSize])
        let (data,http)=try await raw(start)
        try check(data,http,known:[key])
        struct InitResponse:Decodable {let upload_id:String}
        let id=try JSONDecoder().decode(InitResponse.self,from:data).upload_id
        guard UUID(uuidString:id) != nil,id==id.lowercased() else{throw WorkerError.invalid("Invalid staged upload ID.")}
        let reader=try FileHandle(forReadingFrom:file)
        defer{try? reader.close()}
        var remaining=size,index=0
        let totalChunks=(size+Self.chunkSize-1)/Self.chunkSize
        await report("Uploading chunks 0 of \(totalChunks)…")
        while remaining>0 {
            try Task.checkCancellation()
            let count=min(remaining,Self.chunkSize)
            guard let bytes=try reader.read(upToCount:count),bytes.count==count else {throw WorkerError.invalid("Save changed while uploading.")}
            var chunk=request("api/upload/\(id)/chunk/\(index)",method:"POST",key:key)
            chunk.setValue("application/octet-stream",forHTTPHeaderField:"Content-Type")
            chunk.httpBody=bytes
            let (response,status)=try await raw(chunk)
            try check(response,status,known:[key])
            struct ChunkResponse:Decodable {let ok:Bool;let index:Int}
            let ack=try JSONDecoder().decode(ChunkResponse.self,from:response)
            guard ack.ok,ack.index==index else{throw WorkerError.invalid("Chunk confirmation failed.")}
            remaining-=count;index+=1
            await report("Uploading chunks \(index) of \(totalChunks)…")
        }
        await report("Finalizing save upload…")
        guard (try reader.read(upToCount:1) ?? Data()).isEmpty else{throw WorkerError.invalid("Save changed while uploading.")}
        let (completed,status)=try await raw(request("api/upload/\(id)/complete",method:"POST",key:key))
        try check(completed,status,known:[key])
        struct CompleteResponse:Decodable {let ok:Bool;let upload_id:String}
        let ack=try JSONDecoder().decode(CompleteResponse.self,from:completed)
        guard ack.ok,ack.upload_id==id else{throw WorkerError.invalid("Upload completion was not confirmed.")}
        return id
    }
    // Job IDs are opaque server identifiers, not necessarily UUIDs. Limit to
    // a single URL-safe path segment, with no escaping or normalization.
    public static func validJob(_ id: String) -> Bool {
        let bytes=id.utf8
        return (1...128).contains(bytes.count) && bytes.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0==45 || $0==95
        }
    }
    public static func decodeCreatedJob(_ data:Data,status:Int) throws -> Job {
        guard let object=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any] else {
            throw WorkerError.submissionUnconfirmed("HTTP \(status), response is not a JSON object")
        }
        guard let id=object["job_id"] as? String else {
            throw WorkerError.submissionUnconfirmed("HTTP \(status), missing string job_id")
        }
        guard validJob(id) else {
            throw WorkerError.submissionUnconfirmed("HTTP \(status), unsupported job ID format, length \(id.utf8.count)")
        }
        let token:String?
        if let raw=object["job_token"], !(raw is NSNull) {
            guard let value=raw as? String,value.utf8.count<=4096,
                !value.utf8.contains(where:{$0<32 || $0==127}) else {
                throw WorkerError.submissionUnconfirmed("HTTP \(status), invalid job token format")
            }
            token=value.isEmpty ? nil : value
        } else { token=nil }
        return Job(job_id:id,job_token:token)
    }
    private func jobRequest(_ job: Job, key: String, result: Bool = false,replacement:Credentials?=nil) throws -> URLRequest {
        guard Self.validJob(job.job_id) else { throw WorkerError.invalid("Invalid job ID") }
        return request("api/v1/jobs/\(job.job_id)\(result ? "/result" : "")", key: key, token: job.job_token,replacement:replacement)
    }
    private func waitForRetry(_ request:URLRequest,deadline:ContinuousClock.Instant) async throws {
        let eligible=await cooldowns.eligible(for:request.url)
        let now=Date()
        let delay=try RetryPolicy.activeWait(until:eligible,deadline:.distantFuture,now:now)
        try await pauseBeforeDeadline(delay,deadline:deadline,cooldown:true)
    }

    private func waitAfterFailure(_ request:URLRequest,attempt:Int,retryAfter:String?,deadline:ContinuousClock.Instant,message:String,report:@Sendable (String)async->Void)async throws {
        let now=Date()
        let eligible=now.addingTimeInterval(RetryPolicy.delay(attempt:attempt,retryAfter:retryAfter,now:now))
        if retryAfter != nil {await cooldowns.deferUntil(eligible,for:request.url)}
        let delay=try RetryPolicy.activeWait(until:eligible,deadline:.distantFuture,now:now)
        await report("\(message) — retrying known job in \(Int(delay.rounded(.up))) seconds")
        try await pauseBeforeDeadline(max(0,eligible.timeIntervalSinceNow),deadline:deadline,cooldown:retryAfter != nil)
    }

    private func pauseBeforeDeadline(_ seconds:TimeInterval,deadline:ContinuousClock.Instant,cooldown:Bool=false)async throws {
        try Task.checkCancellation()
        let next=ContinuousClock.now.advanced(by:.seconds(seconds))
        guard next<deadline else {
            if cooldown && seconds>0 {throw WorkerRetryDeferred()}
            throw WorkerError.expired
        }
        if seconds>0 {try await Task.sleep(until:next,clock:.continuous)}
    }

    private func retryGet(_ req: URLRequest, job:Job, deadline: ContinuousClock.Instant, limit:Int=WorkerClient.jobStatusLimit, onTransientHTTP: @escaping @Sendable (Int) async -> Void = {_ in}, report: @escaping @Sendable (String) async -> Void) async throws -> Data {
        for attempt in 0...5 {
            try Task.checkCancellation(); guard ContinuousClock.now < deadline else { throw WorkerError.expired }
            try await waitForRetry(req,deadline:deadline)
            var retryAfter: String? = nil; var message = "Network connection lost"
            do {
                let (data,http) = try await beforeDeadline(req,deadline:deadline) { [self] in
                    try await raw($0,limit:limit)
                }
                if (200..<300).contains(http.statusCode) { return data }
                if RetryPolicy.recoverable(http.statusCode) {
                    await onTransientHTTP(http.statusCode)
                    if attempt==5,let header=http.value(forHTTPHeaderField:"Retry-After") {
                        await cooldowns.deferUntil(Date().addingTimeInterval(RetryPolicy.delay(attempt:attempt,retryAfter:header)),for:req.url)
                    }
                }
                if !RetryPolicy.recoverable(http.statusCode) || attempt == 5 { try check(data,http,known:[req.value(forHTTPHeaderField:"X-Worker-Key") ?? "",job.job_id,job.job_token ?? ""]) }
                retryAfter = http.value(forHTTPHeaderField: "Retry-After"); message = "HTTP \(http.statusCode)"
            } catch let e as WorkerError { throw e } catch let e as URLError {
                guard !Task.isCancelled, [.timedOut,.networkConnectionLost,.notConnectedToInternet,.cannotConnectToHost,.cannotFindHost,.dnsLookupFailed].contains(e.code), attempt < 5 else { throw e }
                message="GarlicSaves request interrupted (network code \(e.code.rawValue))"
            }
            try await waitAfterFailure(req,attempt:attempt,retryAfter:retryAfter,deadline:deadline,message:message,report:report)
        }
        throw WorkerError.expired
    }
    public func finish(job: Job, key: String, onTransientHTTP: @escaping @Sendable (Int) async -> Void = {_ in}, report: @escaping @Sendable (String) async -> Void) async throws -> Data {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer{try? FileManager.default.removeItem(at:folder)}
        let file=folder.appendingPathComponent("result.zip")
        do {try await finishToFile(job:job,key:key,destination:file,onTransientHTTP:onTransientHTTP,report:report)}
        catch let failure as WorkerJobFailed {throw WorkerError.invalid(failure.reason)}
        return try Data(contentsOf:file)
    }

    /// The app uses a private per-job staging URL. A failed or interrupted
    /// download never changes the persisted accepted job identifier.
    public func finishToFile(job:Job,key:String,destination:URL,onTransientHTTP:@escaping @Sendable (Int) async -> Void={_ in},onJobLogs:@escaping @Sendable ([String],Bool) async -> Void={_,_ in},localLogDetails:Bool=false,report:@escaping @Sendable (String) async -> Void)async throws {
        try await finishToFile(job:job,key:key,destination:destination,
                               deadline:ContinuousClock.now.advanced(by:.seconds(30*60)),
                               onTransientHTTP:onTransientHTTP,onJobLogs:onJobLogs,localLogDetails:localLogDetails,report:report)
    }

    func finishToFile(job:Job,key:String,destination:URL,deadline:ContinuousClock.Instant,onTransientHTTP:@escaping @Sendable (Int) async -> Void={_ in},onJobLogs:@escaping @Sendable ([String],Bool) async -> Void={_,_ in},localLogDetails:Bool=false,report:@escaping @Sendable (String) async -> Void)async throws {
        var schedule=WorkerSavePoll()
        var previousLabel:String?
        while ContinuousClock.now<deadline {
            let data=try await retryGet(jobRequest(job,key:key),job:job,deadline:deadline,onTransientHTTP:onTransientHTTP,report:report)
            let status=try JSONDecoder().decode(JobStatus.self,from:data)
            if ["queued","running"].contains(status.status),status.progressLabel != previousLabel {
                previousLabel=status.progressLabel
                await report(status.progressLabel)
            }
            let lines=await jobLogs.additions(for:job,workerKey:key,installationID:installationCredential?.installation_id,entries:status.logs,localDisplay:localLogDetails)
            if !lines.isEmpty {
                try Task.checkCancellation()
                await onJobLogs(lines,status.status=="running")
            }
            if status.status=="failed" {throw WorkerJobFailed(redactedServerText(status.error ?? "Worker job failed",known:[key,job.job_id,job.job_token ?? ""]))}
            if status.status=="done" {
                await report("Downloading result")
                let req=try jobRequest(job,key:key,result:true)
                for attempt in 0...5 {
                    try Task.checkCancellation()
                    guard ContinuousClock.now<deadline else{throw WorkerError.expired}
                    try await waitForRetry(req,deadline:deadline)
                    var retryAfter:String?,message="Network connection lost"
                    do {
                        let (temporary,response)=try await beforeDeadline(req,deadline:deadline,discard:{
                            try? FileManager.default.removeItem(at:$0.0)
                        }) { [self] in try await session.download(for:$0) }
                        defer{try? FileManager.default.removeItem(at:temporary)}
                        guard let http=response as? HTTPURLResponse else{throw WorkerError.invalid("Missing HTTP response")}
                        let size=try temporary.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
                        guard Self.resultFitsLimit(written:Int64(size),expected:http.expectedContentLength) else {
                            throw WorkerError.invalid("Worker result exceeds the supported size limit.")
                        }
                        if (200..<300).contains(http.statusCode) {
                            guard size>4,try DiskSaveIO.prefix(temporary,count:4)==Data([80,75,3,4]) else{throw WorkerError.invalid("Result is not a nonempty ZIP archive")}
                            try Task.checkCancellation()
                            guard ContinuousClock.now<deadline else{throw WorkerError.expired}
                            let fm=FileManager.default
                            if fm.fileExists(atPath:destination.path) {try fm.removeItem(at:destination)}
                            try fm.moveItem(at:temporary,to:destination)
                            #if os(iOS)
                            try fm.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication],ofItemAtPath:destination.path)
                            #endif
                            return
                        }
                        if RetryPolicy.recoverable(http.statusCode) {
                            await onTransientHTTP(http.statusCode)
                            if attempt==5,let header=http.value(forHTTPHeaderField:"Retry-After") {
                                await cooldowns.deferUntil(Date().addingTimeInterval(RetryPolicy.delay(attempt:attempt,retryAfter:header)),for:req.url)
                            }
                        }
                        if !RetryPolicy.recoverable(http.statusCode) || attempt==5 {try check(try DiskSaveIO.prefix(temporary,count:65536),http,known:[key,job.job_id,job.job_token ?? ""])}
                        retryAfter=http.value(forHTTPHeaderField:"Retry-After");message="HTTP \(http.statusCode)"
                    } catch let e as WorkerError {throw e}
                    catch let e as URLError {
                        if e.code == .cancelled,!Task.isCancelled {
                            throw WorkerError.invalid("Worker result download stopped before it could be validated.")
                        }
                        guard !Task.isCancelled,[.timedOut,.networkConnectionLost,.notConnectedToInternet,.cannotConnectToHost,.cannotFindHost,.dnsLookupFailed].contains(e.code),attempt<5 else{throw e}
                    }
                    try await waitAfterFailure(req,attempt:attempt,retryAfter:retryAfter,deadline:deadline,message:message,report:report)
                }
                throw WorkerError.expired
            }
            guard ["queued","running"].contains(status.status) else{throw WorkerError.invalid("Unexpected worker status: \(status.status)")}
            try await pauseBeforeDeadline(schedule.delay(status:status),deadline:deadline)
        }
        throw WorkerError.expired
    }

    public struct DerivedKeys: Sendable {
        public let receiveKey: Data
        public let sendKey: Data
        public let receiveNonce: Data
        public let sendNonce: Data
        public init(receiveKey:Data,sendKey:Data,receiveNonce:Data,sendNonce:Data){self.receiveKey=receiveKey;self.sendKey=sendKey;self.receiveNonce=receiveNonce;self.sendNonce=sendNonce}
    }
    public var usesHostedPairing:Bool {localDeriver == nil}

    public func checkPairingSubmissionAvailable()async throws {
        guard usesHostedPairing else{return}
        try await WorkerAPILimits.shared.checkPairingSubmission(origin:origin)
    }

    /// Use the same origin, proxy and bounded transport as the PPR request.
    /// This public endpoint must not receive credentials.
    public func transferQueueSnapshot(timeout:TimeInterval=12)async throws->TransferOracleQueueSnapshot {
        let budget=max(1,min(timeout,12))
        var req=request("api/v1/stats")
        req.timeoutInterval=budget
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/json",forHTTPHeaderField:"Accept")
        let (data,http)=try await beforeDeadline(req,deadline:ContinuousClock.now.advanced(by:.seconds(budget))) { [self] in
            try await raw($0,limit:2*1024*1024)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw WorkerError.invalid("GarlicSaves queue check returned HTTP \(http.statusCode).")
        }
        return try TransferOracleQueueSnapshot.parse(data)
    }

    /// A read-only probe of the actual job endpoint, before a console socket
    /// is opened. It cannot guarantee a subsequent POST will succeed.
    public func verifyTransferJobEndpoint(key:String,timeout:TimeInterval=12)async throws {
        try await checkPairingSubmissionAvailable()
        let budget=max(1,min(timeout,12))
        var req=request("api/v1/jobs",key:key)
        req.timeoutInterval=budget
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/json",forHTTPHeaderField:"Accept")
        let (data,http)=try await beforeDeadline(req,deadline:ContinuousClock.now.advanced(by:.seconds(budget))) { [self] in
            try await raw($0,limit:2*1024*1024)
        }
        try check(data,http,known:[key])
        let json=try JSONSerialization.jsonObject(with:data)
        guard json is [Any] || json is [String:Any] else {
            throw WorkerError.invalid("Invalid GarlicSaves job endpoint response.")
        }
    }
    /// Download handshakes keep their socket open while the hosted Oracle queues keys.
    /// The local experimental backend retains its previous absolute deadline.
    public func downloadKeyDeadline(startedAt:Date,helloReceivedAt:Date)->Date {
        localDeriver == nil ? helloReceivedAt.addingTimeInterval(600) : startedAt.addingTimeInterval(180)
    }
    public func downloadHandshakeCompletionDeadline(keyDeadline:Date,keysReceivedAt:Date)->Date {
        localDeriver == nil ? keysReceivedAt.addingTimeInterval(30) : keyDeadline
    }
    public func derivePairingKeys(client:Data,server:Data,key:String,deadline:Date,adaptiveDownloadQueue:Bool=false,report:@escaping @Sendable (String) async -> Void) async throws -> DerivedKeys {
        guard client.count==16,server.count==16 else {throw WorkerError.invalid("Invalid pairing handshake")}
        let remaining=deadline.timeIntervalSinceNow
        guard remaining>0 else{throw WorkerError.expired}
        if let localDeriver {await report("Deriving keys on local JB PS5…");return try await localDeriver(client,server,deadline)}
        return try await deriveRemotePairingKeys(client:client,server:server,key:key,deadline:ContinuousClock.now.advanced(by:.seconds(remaining)),adaptiveDownloadQueue:adaptiveDownloadQueue,report:report)
    }

    private func deriveRemotePairingKeys(client:Data,server:Data,key:String,deadline:ContinuousClock.Instant,adaptiveDownloadQueue:Bool,report:@escaping @Sendable (String) async -> Void)async throws->DerivedKeys {
        let boundary="GarlicPair-\(UUID().uuidString)"
        let fields=[("operation","ppr_derive"),("client_value",client.map{String(format:"%02x",Int($0))}.joined()),("server_value",server.map{String(format:"%02x",Int($0))}.joined())]
        var body=Data()
        for (name,value) in fields { body.append(contentsOf:"--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8) }
        body.append(contentsOf:"--\(boundary)--\r\n".utf8)
        var req=request("api/v1/jobs",method:"POST",key:key)
        req.setValue("multipart/form-data; boundary=\(boundary)",forHTTPHeaderField:"Content-Type")
        req.httpBody=body
        // Give the single POST a little more response time than the general
        // 60-second HTTP default, still bounded by the handshake deadline.
        req.timeoutInterval=90
        let data:Data,http:HTTPURLResponse
        try await WorkerAPILimits.shared.checkPairingSubmission(origin:origin)
        try Task.checkCancellation()
        await report("Submitting pairing derivation…")
        try await WorkerAPILimits.shared.checkPairingSubmission(origin:origin)
        try Task.checkCancellation()
        guard ContinuousClock.now<deadline else{throw WorkerError.expired}
        do {
            (data,http)=try await beforeDeadline(req,deadline:deadline) { [self] in try await raw($0) }
        } catch {
            await WorkerAPILimits.shared.deferUnconfirmedPairing(origin:origin)
            if Task.isCancelled { throw CancellationError() }
            throw WorkerError.submissionUnconfirmed("pairing transport error \((error as NSError).code); reconnect cooldown 120 seconds")
        }
        if http.statusCode==429 {throw await WorkerAPILimits.shared.throttleSubmission(origin:origin,retryAfter:http.value(forHTTPHeaderField:"Retry-After"))}
        if http.statusCode>=500 || http.statusCode==408 {
            await WorkerAPILimits.shared.deferUnconfirmedPairing(origin:origin)
            throw WorkerError.submissionUnconfirmed("pairing HTTP \(http.statusCode); reconnect cooldown 120 seconds")
        }
        try check(data,http,known:[key])
        let job:Job
        do {job=try Self.decodeCreatedJob(data,status:http.statusCode)}
        catch {
            await WorkerAPILimits.shared.deferUnconfirmedPairing(origin:origin)
            throw error
        }
        do {
            return try await finishPairingJob(job,key:key,deadline:deadline,adaptiveDownloadQueue:adaptiveDownloadQueue,report:report)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let reason:String
            if case WorkerError.expired = error {
                reason="Session key request timed out. The PS5 connection must be reopened before requesting new keys. The previous job may still be processing."
            } else {
                reason=error.localizedDescription
            }
            throw WorkerPairingJobInterrupted(job:job,reason:reason,authorizationRelated:GarlicSavesAuthorizationState.isRejection(error))
        }
    }

    private func finishPairingJob(_ job:Job,key:String,deadline initialDeadline:ContinuousClock.Instant,adaptiveDownloadQueue:Bool,report:@escaping @Sendable (String) async -> Void)async throws->DerivedKeys {
        var window=DownloadOracleQueueWindow(base:initialDeadline)
        var deadline=initialDeadline
        await report("Pairing job accepted. Waiting for session keys…")
        while ContinuousClock.now<deadline {
            try Task.checkCancellation()
            let response=try await retryGet(jobRequest(job,key:key),job:job,deadline:deadline,report:report)
            let state=try JSONDecoder().decode(JobStatus.self,from:response)
            if state.status=="failed" { throw WorkerError.invalid("Pairing key derivation failed.") }
            if state.status=="done" {
                await report("Pairing job complete. Receiving session keys…")
                let output=try await retryGet(jobRequest(job,key:key,result:true),job:job,deadline:deadline,limit:65536,report:report)
                guard let dict=try JSONSerialization.jsonObject(with:output) as? [String:Any] else { throw WorkerError.invalid("Invalid pairing key response") }
                func field(_ name:String,_ length:Int) throws -> Data {
                    guard let hex=dict[name] as? String,hex.utf8.count==length*2,
                        let bytes=PairingWire.hexBytes(hex),bytes.count==length else { throw WorkerError.invalid("Invalid derived key format") }
                    return bytes
                }
                return try DerivedKeys(receiveKey:field("key1",16),sendKey:field("key2",16),receiveNonce:field("nonce1",4),sendNonce:field("nonce2",4))
            }
            guard ["queued","running"].contains(state.status) else { throw WorkerError.invalid("Unexpected derivation status") }
            if adaptiveDownloadQueue && window.observe(state) {
                deadline=window.deadline
                await report("Large Oracle queue. Extended session-key wait by \(window.extensionSeconds/60) minutes.")
            }
            await report(state.status=="running" ? "Deriving session keys…" : state.progressLabel)
            try await pauseBeforeDeadline(1,deadline:deadline)
        }
        throw WorkerError.expired
    }
}
