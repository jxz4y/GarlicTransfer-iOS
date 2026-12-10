import Foundation

/// Progress derives from the persisted batch, not the lifetime of a worker task.
public struct QueueBatchProgress:Equatable,Sendable {
    public let done:Int
    public let total:Int
    public var isComplete:Bool {total>0 && done==total}
    /// A dismissal is display-only and never applies to unfinished work.
    public func completedDisplayID(batchID:UUID?,lastItemID:UUID?)->UUID? {
        isComplete ? (batchID ?? lastItemID) : nil
    }
    public init(phases:[String]) {
        total=phases.count
        done=phases.filter{$0=="done"}.count
    }
}

public enum QueueProcessingMode:String,CaseIterable,Sendable {
    case standard="Standard",fast="Fast"
    public var jobLimit:Int {self == .fast ? 2 : 1}
    public static func accountDefault(priority:Bool)->Self {priority ? .fast : .standard}
    public static func allowsFast(priority:Bool,developerOverride:Bool=false)->Bool {
        priority || developerOverride
    }
    public static func preferred(priority:Bool,manual:Self?,developerOverride:Bool=false)->Self {
        guard allowsFast(priority:priority,developerOverride:developerOverride) else{return .standard}
        return manual ?? accountDefault(priority:priority)
    }
}

/// Aggregate load estimate, not worker occupancy. Load does not grant
/// Fast processing access.
public enum ServerLoadPolicy {
    public static func congested(queued:Int,workers:Int,previouslyCongested:Bool)->Bool {
        guard queued>=0,workers>0 else{return true}
        let ratio=Double(queued)/Double(workers)
        return previouslyCongested ? ratio>0.25 : ratio>=0.50
    }
    public static func allowsFast(priority:Bool,congested:Bool,statsAvailable:Bool,developerOverride:Bool=false)->Bool {
        // Kept for callers of the earlier load policy. Neither quiet nor
        // unavailable statistics change account entitlement.
        QueueProcessingMode.allowsFast(priority:priority,developerOverride:developerOverride)
    }
    public static func fresh(timestamp:Date,now:Date)->Bool {
        let age=now.timeIntervalSince(timestamp)
        return age >= -60 && age <= 600
    }
}

/// Prefer already accepted jobs, and never add new work above the selected
/// window size. Submissions within a window are serialized.
public enum QueueWindow {
    /// Fill only open slots, including accepted jobs that are not currently
    /// being polled. Never submit another POST while one is in flight.
    public static func next<ID:Hashable>(known:[ID],pending:[ID],active:Set<ID>,submitting:ID?,limit:Int,allowNew:Bool=true)->ID? {
        let capacity=max(1,min(2,limit))
        guard active.count+(submitting == nil ? 0 : 1)<capacity else{return nil}
        if let id=known.first(where:{!active.contains($0) && $0 != submitting}) {return id}
        guard allowNew,submitting==nil,Set(known).count<capacity else{return nil}
        return pending.first(where:{!active.contains($0) && !known.contains($0)})
    }
    public static func select<ID:Hashable>(known:[ID],pending:[ID],limit:Int)->[ID] {
        var seen=Set<ID>()
        return Array((known+pending).filter{seen.insert($0).inserted}.prefix(max(1,min(2,limit))))
    }
}

/// Only a confirmed HTTP 429 is eligible for a delayed submission retry.
public struct WorkerSubmissionRateLimit:LocalizedError,Sendable {
    public let retryAfter:TimeInterval
    public init(header:String?,now:Date=Date()) {
        retryAfter=RetryPolicy.delay(attempt:0,retryAfter:header ?? "60",now:now)
    }
    init(retryAfter:TimeInterval) {self.retryAfter=retryAfter}
    public var errorDescription:String? {
        "GarlicSaves job rate limit reached. Wait before resuming. Accepted jobs are preserved."
    }
}

public struct AdaptiveQueuePolicy:Sendable {
    public private(set) var limit:Int
    public private(set) var gatewayFailures=0
    public private(set) var rateLimits=0
    public init(mode:QueueProcessingMode) {limit=mode.jobLimit}
    public mutating func noteGateway(_ status:Int)->Bool {
        guard [502,503,504].contains(status) else{return false}
        gatewayFailures+=1
        if gatewayFailures>=2 && limit>1 {limit=1;return true}
        return false
    }
    public mutating func noteRateLimit()->Bool {
        rateLimits+=1;limit=1
        return rateLimits==1
    }
}

public enum QueueRecovery {
    public static let savedInputPhase="saved-input"
    public static func isActivePhase(_ phase:String)->Bool {phase != "done" && phase != savedInputPhase}
    /// Only untouched pending inputs can move to another hosted server.
    /// Unknown phases and unresolved submissions stay bound to the old server.
    public static func blocksHostedServerChange(phase:String,hasRemoteBinding:Bool,hasOutput:Bool)->Bool {
        guard isActivePhase(phase) else{return false}
        return phase != "pending" || hasRemoteBinding || hasOutput
    }
    /// A terminal worker failure can be reset explicitly, but a missing or
    /// unconfirmed accepted job must never be treated as a confirmed failure.
    public static func canResetConfirmedHostedFailure(phase:String,hasJob:Bool,hasOutput:Bool,unavailable:Bool)->Bool {
        phase=="failed" && hasJob && !hasOutput && !unavailable
    }
    public static func shouldArchiveRevokedInput(phase:String,hasRemoteBinding:Bool,hasOutput:Bool,localSelected:Bool)->Bool {
        isActivePhase(phase) && phase != "local-interrupted" && !hasOutput && (!localSelected || hasRemoteBinding)
    }
    /// An explicit Encrypt/Resign handoff can repeat a completed result.
    /// Keep the existing failed-job behavior; every other phase (including
    /// unknown future phases) still participates in duplicate detection.
    public static func blocksExplicitResultHandoff(phase:String)->Bool {
        phase != "done" && phase != "failed" && phase != savedInputPhase
    }
    public static func isUnconfirmed(phase:String,hasJob:Bool)->Bool {
        phase=="submitting" && !hasJob
    }
    public static func blocksNewSubmissions(phase:String,hasJob:Bool)->Bool {
        isUnconfirmed(phase:phase,hasJob:hasJob) || phase=="failed"
    }
    public static func canRetryFailed(phase:String,hasJob:Bool,hasOutput:Bool)->Bool {
        phase=="failed" && hasJob && !hasOutput
    }
    public static func canRemoveLocally(phase:String,hasOutput:Bool,hasDependents:Bool)->Bool {
        ["pending","known","submitting","failed","local-interrupted"].contains(phase) && !hasOutput && !hasDependents
    }
}

/// Experimental remote decrypt batches are bounded by the current iOS archive
/// ceiling, not the worker's maximum number of images.
public enum BatchDecryptPolicy {
    public static let maxCount=20
    public static let maxBytes=WorkerClient.maxRemoteInput
    public struct Input:Sendable {
        public let id:UUID
        public let group:String
        public let name:String
        public let size:Int
        public init(id:UUID,group:String,name:String,size:Int) {self.id=id;self.group=group;self.name=name;self.size=size}
    }
    public static func safeName(_ name:String)->Bool {
        name.range(of:#"^sdimg_[A-Za-z0-9_-][A-Za-z0-9_.-]{0,119}$"#,options:.regularExpression) != nil &&
        !name.lowercased().hasSuffix(".zip")
    }
    public static func select(_ inputs:[Input],starting id:UUID)->[UUID] {
        guard let first=inputs.first(where:{$0.id==id}),safeName(first.name),first.size>4096,first.size<=maxBytes-1024 else{return [id]}
        var chosen=[first.id],names=Set([first.name.lowercased()]),total=first.size+1024
        for input in inputs where input.id != id && input.group==first.group {
            guard chosen.count<maxCount else{break}
            let name=input.name.lowercased()
            guard safeName(input.name),input.size>4096,input.size<=maxBytes-total-1024,
                  !names.contains(name),!names.contains(name+".bin"),
                  !(name.hasSuffix(".bin") && names.contains(String(name.dropLast(4)))) else{continue}
            names.insert(name);chosen.append(input.id);total+=input.size+1024
        }
        return chosen
    }
    public static func validateReturnedNames(expected:[String],actual:[String])throws {
        guard !expected.isEmpty,expected.count==Set(expected).count,actual.count==expected.count,Set(expected)==Set(actual) else {
            throw WorkerError.invalid("Batch returned missing or unexpected save folders. Accepted job retained; originals are unchanged.")
        }
    }
}

/// Compatible hosted encryption batches preserve independent save roots.
/// Never combine roots into a shared image.
public enum EncryptionQueueGrouping {
    /// Hosted encryption uses its own existing archive ceiling.
    public static let maxCount=BatchDecryptPolicy.maxCount

    public static func eligible(officialHosted:Bool,account:String,hasTitleOverride:Bool,retryIndividually:Bool)->Bool {
        officialHosted && AccountID.valid(account) && !hasTitleOverride && !retryIndividually
    }
    public struct Entry:Sendable {
        public let id:UUID
        public let account:String
        public init(id:UUID,account:String) {self.id=id;self.account=account}
    }
    public static func groups(_ entries:[Entry])->[[UUID]] {
        var groups:[[UUID]]=[],accounts:[String]=[],seen=Set<UUID>()
        for entry in entries where seen.insert(entry.id).inserted {
            let account=entry.account.lowercased()
            if AccountID.valid(account),let index=accounts.indices.last(where:{
                accounts[$0]==account && groups[$0].count<maxCount
            }) {
                groups[index].append(entry.id)
            } else {
                groups.append([entry.id])
                accounts.append(AccountID.valid(account) ? account : "")
            }
        }
        return groups
    }
}

// Preserve the legacy selection at migration; never silently fall back to the other backend.
public enum TransferOraclePolicy {
    public static func initialChoice(saved:Bool?,legacyLocal:Bool)->Bool {saved ?? legacyLocal}
    public static func ready(local:Bool,localConfigured:Bool,remoteAuthorized:Bool)->Bool {
        local ? localConfigured : remoteAuthorized
    }
}

public protocol QueueSubmissionEntry:Identifiable where ID == UUID {
    var phase:String {get set}
    var job:Job? {get set}
}

public enum QueueSubmissionCheckpoint {
    public struct Acceptance:Codable {
        public let ids:Set<UUID>
        public let job:Job

        public init(ids:Set<UUID>,job:Job) {self.ids=ids;self.job=job}

        public func applying<Entry:QueueSubmissionEntry>(to items:[Entry])throws->[Entry]? {
            var next=items
            let indices=next.indices.filter{ids.contains(next[$0].id) && QueueRecovery.isUnconfirmed(phase:next[$0].phase,hasJob:next[$0].job != nil)}
            // A checkpoint already containing the accepted or completed work
            // takes precedence over a receipt left behind after a successful write.
            guard !indices.isEmpty else{return nil}
            guard Set(indices.map{next[$0].id})==ids else {
                throw WorkerError.invalid("Cannot reconcile the accepted job receipt with the queue.")
            }
            for i in indices {next[i].job=job;next[i].phase="known"}
            return next
        }
    }

    public struct WriteFailure:LocalizedError {
        public let receiptSaved:Bool
        public var errorDescription:String? {
            receiptSaved
                ? "Queue checkpoint could not be saved. The accepted job is recoverable when you reopen or resume the queue."
                : "Queue checkpoint and recovery receipt could not be saved. Keep the app open and resume to save the accepted job identifier."
        }
    }

    public static func reset<Entry:QueueSubmissionEntry>(
        _ items:[Entry],ids:Set<UUID>,clearBatch:(inout Entry)->Void,write:([Entry])throws->Void
    )throws->[Entry] {
        var next=items
        for i in next.indices where ids.contains(next[i].id) {
            next[i].phase="pending"
            clearBatch(&next[i])
        }
        try write(next)
        return next
    }

    /// Retain the accepted state in memory even if neither durable write succeeds.
    /// The already-written submitting checkpoint still prevents duplicate POSTs.
    public static func record<Entry:QueueSubmissionEntry>(
        _ acceptance:Acceptance,items:[Entry],publish:([Entry])->Void,
        write:([Entry])throws->Void,writeReceipt:(Acceptance)throws->Void
    )throws {
        guard let next=try acceptance.applying(to:items) else{throw WorkerError.invalid("Accepted job is missing from the queue.")}
        do {try write(next)}
        catch {
            publish(next)
            do {try writeReceipt(acceptance)}
            catch {throw WriteFailure(receiptSaved:false)}
            throw WriteFailure(receiptSaved:true)
        }
        publish(next)
    }
}

/// Display uses committed batch membership. Completed members share the exact
/// accepted job and the timestamp assigned by their atomic result checkpoint.
public enum QueueBatchDisplay {
    private enum Key:Hashable {
        case active(UUID)
        case completed(Job,Date)
        case single(UUID)
    }

    public static func groups<Entry:QueueSubmissionEntry>(
        _ entries:[Entry],batchID:KeyPath<Entry,UUID?>,completedAt:KeyPath<Entry,Date?>
    )->[[Entry]] {
        var indices:[Key:Int]=[:]
        var groups:[[Entry]]=[]
        for entry in entries {
            let key:Key
            if let batch=entry[keyPath:batchID] {key = .active(batch)}
            else if entry.phase=="done",let job=entry.job,let stamp=entry[keyPath:completedAt] {
                key = .completed(job,stamp)
            } else {key = .single(entry.id)}
            if let index=indices[key] {groups[index].append(entry)}
            else {indices[key]=groups.count;groups.append([entry])}
        }
        return groups
    }
}

/// Keep fixed queue status labels available in Privacy Mode without exposing
/// detailed messages supplied by a remote worker.
public struct QueueDisplayMessage: Equatable, Sendable {
    private let detail: String
    private let privateText: String

    public init(detail: String, privateText: String) {
        self.detail = detail
        self.privateText = privateText
    }

    public func text(privateMode: Bool) -> String {
        privateMode ? privateText : detail
    }
}
