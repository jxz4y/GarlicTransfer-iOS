import Foundation

public enum DeviceAuthorizationError: LocalizedError, Equatable {
    case invalidRequest, denied, missingCode, expiredCode, requestLimit, unexpectedStatus(Int)
    case customCodeEndpointNotFound, customTokenEndpointNotFound

    public var errorDescription:String? {
        switch self {
        case .invalidRequest:return "GarlicSaves rejected the device authorization request."
        case .denied:return "GarlicSaves authorization was denied. Request a new code to try again."
        case .missingCode:return "GarlicSaves could not find this device code. Request a new code."
        case .customCodeEndpointNotFound:return "The selected server returned HTTP 404 for /api/v1/device/code. Ask its administrator whether device authorization is supported."
        case .customTokenEndpointNotFound:return "The selected server returned HTTP 404 for /api/v1/device/token. Request a new code or contact its administrator."
        case .expiredCode:return "This GarlicSaves device code expired or was already used. Request a new code."
        case .requestLimit:return "GarlicSaves device-code request limit reached. Wait before requesting a new code."
        case .unexpectedStatus(let status):return "GarlicSaves authorization failed (HTTP \(status))."
        }
    }
}

enum WorkerAuthorizationPolicy {
    enum Poll {case authorized, wait(TimeInterval)}
    static func poll(status:Int,interval:TimeInterval,retryAfter:String?)throws->Poll {
        switch status {
        case 200:return .authorized
        case 202:return .wait(max(3,interval))
        case 429:return .wait(max(3,interval,retryAfter.map{RetryPolicy.delay(attempt:0,retryAfter:$0)} ?? 3))
        case 400:throw DeviceAuthorizationError.invalidRequest
        case 403:throw DeviceAuthorizationError.denied
        case 404:throw DeviceAuthorizationError.missingCode
        case 410:throw DeviceAuthorizationError.expiredCode
        default:throw DeviceAuthorizationError.unexpectedStatus(status)
        }
    }

    static func nextPoll(now:Date,wait:TimeInterval,deadline:Date)throws->Date {
        let next=now.addingTimeInterval(wait)
        guard next<deadline else{throw DeviceAuthorizationError.expiredCode}
        return next
    }
}

/// Shared per origin across client recreation. Server limits still govern
/// other devices and IP changes outside this process.
actor WorkerAPILimits {
    static let shared=WorkerAPILimits(persistCooldowns:true)
    private let persistCooldowns:Bool
    init(persistCooldowns:Bool=false) {self.persistCooldowns=persistCooldowns}

    private func savedCooldown(_ kind:String,_ origin:URL)->Date {
        guard persistCooldowns else{return .distantPast}
        return Date(timeIntervalSince1970:UserDefaults.standard.double(forKey:"GarlicSaves.cooldown."+kind+"."+origin.absoluteString))
    }
    private func persist(_ date:Date,_ kind:String,_ origin:URL) {
        if persistCooldowns {UserDefaults.standard.set(date.timeIntervalSince1970,forKey:"GarlicSaves.cooldown."+kind+"."+origin.absoluteString)}
    }
    private var requests:[URL:[Date]]=[:]
    private var codeCooldowns:[URL:Date]=[:]
    private var submissionCooldowns:[URL:Date]=[:]
    private var pairingUnconfirmedCooldowns:[URL:Date]=[:]

    func reserveDeviceCode(origin:URL,now:Date=Date())throws {
        let recent=(requests[origin] ?? []).filter{now.timeIntervalSince($0)<3600}
        guard recent.count<20,max(codeCooldowns[origin] ?? .distantPast,savedCooldown("device",origin))<=now else{throw DeviceAuthorizationError.requestLimit}
        requests[origin]=recent+[now]
    }

    func throttleDeviceCode(origin:URL,retryAfter:String?) {
        let next=Date().addingTimeInterval(RetryPolicy.delay(attempt:0,retryAfter:retryAfter ?? "3600"))
        codeCooldowns[origin]=next;persist(next,"device",origin)
    }

    func checkSubmission(origin:URL,now:Date=Date())throws {
        let left=max(submissionCooldowns[origin] ?? .distantPast,savedCooldown("jobs",origin)).timeIntervalSince(now)
        if left>0 {throw WorkerSubmissionRateLimit(retryAfter:left)}
    }

    /// An ambiguous PPR POST may have created a job. This local backoff is
    /// separate from server rate limits and does not block ordinary saves.
    func checkPairingSubmission(origin:URL,now:Date=Date())throws {
        try checkSubmission(origin:origin,now:now)
        let left=max(pairingUnconfirmedCooldowns[origin] ?? .distantPast,savedCooldown("ppr-unconfirmed",origin)).timeIntervalSince(now)
        if left>0 {
            throw WorkerError.invalid("Previous GarlicSaves session-key submission is unconfirmed. Check the dashboard and wait \(Int(ceil(min(left,120)))) seconds before reconnecting.")
        }
    }

    func deferUnconfirmedPairing(origin:URL,now:Date=Date()) {
        let next=max(pairingUnconfirmedCooldowns[origin] ?? .distantPast,savedCooldown("ppr-unconfirmed",origin),now.addingTimeInterval(120))
        pairingUnconfirmedCooldowns[origin]=next
        persist(next,"ppr-unconfirmed",origin)
    }

    func throttleSubmission(origin:URL,retryAfter:String?,now:Date=Date())->WorkerSubmissionRateLimit {
        let rate=WorkerSubmissionRateLimit(header:retryAfter,now:now)
        let next=max(submissionCooldowns[origin] ?? .distantPast,savedCooldown("jobs",origin),now.addingTimeInterval(rate.retryAfter))
        submissionCooldowns[origin]=next;persist(next,"jobs",origin)
        return WorkerSubmissionRateLimit(retryAfter:next.timeIntervalSince(now))
    }
}

struct WorkerSavePoll {
    private var previous:String?
    private var wait:TimeInterval=2
    mutating func delay(status:JobStatus)->TimeInterval {
        let progress=status.progressLabel
        if status.status=="queued",previous==progress {wait=min(wait*2,10)}
        else {wait=2}
        previous=progress
        return wait
    }
}

public enum WorkerReauthorization {
    /// Installation identity is not proof that a replacement key can read a job.
    public static func requiresJobVerification(previous:Credentials?,replacement:Credentials,hasBoundWork:Bool,hasUnidentifiedWork:Bool)throws->Bool {
        guard hasBoundWork else{return false}
        guard let previous,let account=previous.username,!account.isEmpty,account==replacement.username,
              !previous.installation_id.isEmpty,!replacement.installation_id.isEmpty else {
            throw WorkerError.invalid("Use the original GarlicSaves account to protect the current queue.")
        }
        guard previous.installation_id==replacement.installation_id || !hasUnidentifiedWork else {
            throw WorkerError.invalid("An unconfirmed job belongs to the original installation. Check the GarlicSaves dashboard before switching credentials.")
        }
        return true
    }
}

public enum GarlicSavesAuthorizationState: Equatable {
    case missing, checking, verified, rejected, unavailable

    public static func resolve(hasCredentials:Bool,checking:Bool,verified:Bool,rejected:Bool,unavailable:Bool)->Self {
        guard hasCredentials else{return .missing}
        if rejected {return .rejected}
        if checking {return .checking}
        if verified {return .verified}
        // A stored key without a completed check is not verified. Only an
        // active request can display the checking state.
        return .unavailable
    }

    /// An unavailable account endpoint does not prove revocation. A previously
    /// rejected credential stays blocked until a successful verification or replacement.
    public static func allowsRemoteWork(hasCredentials:Bool,rejected:Bool)->Bool {
        hasCredentials && !rejected
    }

    public static let reauthorizeMessage="GarlicSaves authorization is no longer valid. Reauthorize in Settings. Existing saves and accepted jobs are kept."
    static let installationMismatchMessage="Installation authorization no longer matches. Reauthorize GarlicSaves on this device."

    public static func isInstallationMismatch(_ error:Error)->Bool {
        if case WorkerError.http(403,let reason)=error {return reason==installationMismatchMessage}
        return false
    }

    public static func needsAccountVerification(_ error:Error)->Bool {
        if let pairing=error as? WorkerPairingJobInterrupted {return pairing.authorizationRelated}
        return isRejection(error)
    }

    public static func isRejection(_ error:Error)->Bool {
        if case WorkerError.http(let code, _) = error {return code==401 || code==403}
        return false
    }
}
