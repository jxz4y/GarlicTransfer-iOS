import SwiftUI
import UIKit
import Security
import CryptoKit
import UniformTypeIdentifiers
import GarlicCore

enum AppBuild {
    static var installed:AppBuildVersion? {
        let info=Bundle.main.infoDictionary ?? [:]
        let version=(info["GarlicBuildVersion"] as? String) ?? (info["CFBundleShortVersionString"] as? String) ?? ""
        let number=(info["GarlicBuildNumber"] as? String) ?? (info["CFBundleVersion"] as? String) ?? ""
        guard let build=Int(number) else{return nil}
        return AppBuildVersion(version:version,build:build)
    }
    static var display:String {
        if let installed {return "\(installed.version) (\(installed.build))"}
        return "Unknown version"
    }
}
private enum UpdateTokenStore {
    static func query(publishing:Bool)->[String:Any] {
        [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"GarlicTransfer.iOS",kSecAttrAccount as String:publishing ? "github-publish-token" : "github-update-token"]
    }
    static func load()->String? {
        var q=query(publishing:false);q[kSecReturnData as String]=true;q[kSecMatchLimit as String]=kSecMatchLimitOne
        var value:CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&value)==errSecSuccess,let data=value as? Data else{return nil}
        return String(data:data,encoding:.utf8)
    }
    static func save(_ token:String)throws {
        let query=query(publishing:false)
        var entry=query
        let value=Data(token.utf8)
        let rc=SecItemUpdate(query as CFDictionary,[kSecValueData as String:value,kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as CFDictionary)
        if rc==errSecItemNotFound {
            entry[kSecValueData as String]=value
            entry[kSecAttrAccessible as String]=kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(entry as CFDictionary,nil)==errSecSuccess else{throw WorkerError.invalid("Cannot save GitHub token.")}
        } else if rc != errSecSuccess {throw WorkerError.invalid("Cannot save GitHub token.")}
    }
    static func remove(publishing:Bool=false)throws {
        let rc=SecItemDelete(query(publishing:publishing) as CFDictionary)
        guard rc==errSecSuccess || rc==errSecItemNotFound else{throw WorkerError.invalid("Cannot remove GitHub token from Keychain")}
    }
}
// Only public release metadata is journaled. An uncertain dispatch is never
// automatically replayed, including after a process restart.
struct PublicPromotionAttempt:Codable {
    let metadata:Data
    let signature:String
    let checkRunID:Int64
    var workflowRunID:Int64?
    var verified:Bool
    var prepared:PreparedPublicUpdate? {PreparedPublicUpdate.parse(metadata)}
}
private enum PublicPromotionJournal {
    static func url()throws->URL {
        try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            .appendingPathComponent("public-promotion-attempt.json")
    }
    static func load()throws->PublicPromotionAttempt? {
        let file=try url()
        guard FileManager.default.fileExists(atPath:file.path) else{return nil}
        let info=try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard info.isRegularFile==true,info.isSymbolicLink != true,(1...16384).contains(info.fileSize ?? 0) else{
            throw WorkerError.invalid("Previous publication must be reconciled in GitHub Actions.")
        }
        let attempt=try JSONDecoder().decode(PublicPromotionAttempt.self,from:Data(contentsOf:file))
        guard let prepared=attempt.prepared,attempt.checkRunID>0,attempt.checkRunID != prepared.runID,
              prepared.verifiesWithBundledKeys(signature:attempt.signature),
              attempt.workflowRunID.map({$0>0 && $0 != prepared.runID && $0 != attempt.checkRunID}) ?? !attempt.verified else{
            throw WorkerError.invalid("Previous publication must be reconciled in GitHub Actions.")
        }
        return attempt
    }
    static func save(_ attempt:PublicPromotionAttempt)throws {
        try JSONEncoder().encode(attempt).write(to:try url(),options:[.atomic,.completeFileProtection])
    }
}
@MainActor final class UpdateMonitor:ObservableObject {
    static let shared=UpdateMonitor()
    @Published private(set) var hasLegacyToken=UpdateTokenStore.load() != nil
    @Published private(set) var developerUpdatesEnabled=UserDefaults.standard.bool(forKey:"developerUpdatesEnabled")
    @Published private var prefersActions=UserDefaults.standard.bool(forKey:"updateUseActions")
    @Published private var actionsChannel=ActionsBuildChannel.persisted(UserDefaults.standard.string(forKey:"updateActionsChannel") ?? "")
    enum UpdateSource:String,Hashable {
        case publicReleases, main, candidate
        var label:String {
            switch self {
            case .publicReleases:return "Public releases"
            case .main:return "Developer"
            case .candidate:return "Release Candidate"
            }
        }
    }
    var selectedSource:UpdateSource {
        guard wantsActions else{return .publicReleases}
        return actionsChannel == .candidate ? .candidate : .main
    }
    var wantsActions:Bool {hasLegacyToken && prefersActions}
    var useActions:Bool {developerAccessGranted && wantsActions}
    // The developer menu visibility is persisted separately from token authorization.
    // Preview state is session-only and never passed into the worker or verified account model.
    @Published private(set) var supporterPreviewEnabled=false
    @Published private(set) var nonPriorityPreviewEnabled=false
    var previewsNonPriority:Bool {developerAccessGranted && nonPriorityPreviewEnabled}
    func setNonPriorityPreview(_ enabled:Bool) {
        nonPriorityPreviewEnabled=developerAccessGranted && enabled
        if nonPriorityPreviewEnabled {supporterPreviewEnabled=false}
    }
    @Published var supporterPreviewPlan:SupporterPreviewPlan = .monthly
    @Published var supporterPreviewDays=18
    func setSupporterPreview(_ enabled:Bool) {
        supporterPreviewEnabled=developerAccessGranted && enabled
        if supporterPreviewEnabled {nonPriorityPreviewEnabled=false}
    }
    var supporterPreviewMembership:SupporterMembership? {
        guard developerAccessGranted,supporterPreviewEnabled else{return nil}
        return .preview(plan:supporterPreviewPlan,days:supporterPreviewDays)
    }
    func unlockDeveloperUpdates() {
        developerUpdatesEnabled=true
        UserDefaults.standard.set(true,forKey:"developerUpdatesEnabled")
        refreshPublishingAccess()
        Task{await refreshReadAccess()}
    }
    func hideDeveloperUpdates() {
        guard !busy else{return}
        // Menu visibility is presentation only. Keep verified access,
        // the chosen update source and active developer settings intact.
        developerUpdatesEnabled=false
        UserDefaults.standard.set(false,forKey:"developerUpdatesEnabled")
    }
    @Published private(set) var checkingReadAccess=false
    @Published private(set) var readAccessVerified=false
    private var readFingerprint:Data?
    private var readCheckedAt:TimeInterval?
    private var readGeneration=0
    private var readTask:Task<Void,Never>?
    var canOverrideFast:Bool {developerAccessGranted}
    var developerAccessGranted:Bool {
        guard hasLegacyToken,readAccessVerified,
              let checked=readCheckedAt,ProcessInfo.processInfo.systemUptime-checked<300,
              let token=UpdateTokenStore.load(),!token.isEmpty else{return false}
        return readFingerprint==Data(SHA256.hash(data:Data(token.utf8)))
    }
    private func resetReadAccess() {
        readGeneration+=1;readTask?.cancel();readTask=nil
        readFingerprint=nil;readCheckedAt=nil
        checkingReadAccess=false;readAccessVerified=false
        revokeDeveloperState()
    }
    private func revokeDeveloperState() {
        preparedUpdate=nil;publishingRunID=nil;preparedIPA=nil;invalidatePreparedApproval()
        supporterPreviewEnabled=false
        nonPriorityPreviewEnabled=false
        supporterPreviewPlan = .monthly
        supporterPreviewDays=18
        resetPublishingAccess()
        if cachedLatest?.isActionsArtifact==true {cachedLatest=nil}
    }
    func refreshReadAccess(force:Bool=false)async {
        guard let token=UpdateTokenStore.load(),!token.isEmpty else {
            if readFingerprint != nil || checkingReadAccess || readAccessVerified {resetReadAccess()}
            return
        }
        let fingerprint=Data(SHA256.hash(data:Data(token.utf8)))
        if readFingerprint != fingerprint {resetReadAccess()}
        if let task=readTask {await task.value;return}
        if !force,let checked=readCheckedAt,ProcessInfo.processInfo.systemUptime-checked<(readAccessVerified ? 240 : 60){return}
        let hadAccess=developerAccessGranted
        if !hadAccess {resetReadAccess()}
        readFingerprint=fingerprint;checkingReadAccess=true
        let generation=readGeneration
        let task=Task { [weak self] in
            var verified=false
            do {try await ActionsUpdateCheck.verifyReadAccess(token:token);verified=true}
            catch {}
            guard let self,!Task.isCancelled,self.readGeneration==generation else{return}
            defer{self.checkingReadAccess=false;self.readTask=nil}
            guard self.hasLegacyToken,UpdateTokenStore.load()==token else{return}
            self.readCheckedAt=ProcessInfo.processInfo.systemUptime
            self.readAccessVerified=verified
            if verified {
                self.refreshPublishingAccess()
            } else {
                self.revokeDeveloperState()
                if hadAccess && !self.busy {self.check()}
            }
        }
        readTask=task
        await task.value
    }
    @Published private(set) var tokenMessage=""
    private var tokenConfirmationTask:Task<Void,Never>?
    private func showTokenSavedConfirmation() {
        tokenConfirmationTask?.cancel()
        tokenMessage="GitHub token saved."
        tokenConfirmationTask=Task { [weak self] in
            do {try await Task.sleep(for:.seconds(3))} catch {return}
            guard let self,!Task.isCancelled,self.tokenMessage=="GitHub token saved." else{return}
            self.tokenMessage=""
            self.tokenConfirmationTask=nil
        }
    }
    @Published private(set) var canPublish=false
    @Published private(set) var publishing=false
    @Published private(set) var preparedUpdate:PreparedPublicUpdate?
    @Published private(set) var publishingRunID:Int64?
    @Published private(set) var lastPreparationRunID=Int64(UserDefaults.standard.string(forKey:"lastPublicPreparationRun") ?? "")
    @Published private(set) var preparedIPA:URL?
    @Published private(set) var signedPreflight:SignedPreparedPreflight?
    @Published private(set) var approvedPreflight:SignedPreparedPreflight?
    @Published private(set) var publicationAttempt=try? PublicPromotionJournal.load()
    @Published private(set) var publicationJournalInvalid:Bool = {
        do {_=try PublicPromotionJournal.load();return false} catch{return true}
    }()
    func canStartPublication(_ prepared:PreparedPublicUpdate)->Bool {
        guard !publicationJournalInvalid else{return false}
        guard let attempt=publicationAttempt else{return true}
        return attempt.verified && attempt.prepared?.runID != prepared.runID
    }
    private func rememberPreparation(_ run:Int64) {
        lastPreparationRunID=run
        UserDefaults.standard.set(String(run),forKey:"lastPublicPreparationRun")
    }
    func invalidatePreparedApproval() {
        signedPreflight=nil;approvedPreflight=nil
        if ["Signed promotion preflight passed. Nothing was published.","Exact tested IPA approved."].contains(publishMessage) {publishMessage=""}
    }
    @Published private(set) var publishMessage=""
    private var permissionTask:Task<Void,Never>?
    private var permissionGeneration=0
    private var permissionCache:PublishingAccessCache?
    private var permissionFingerprint:Data?
    @Published private(set) var publishingAccessCheckedAt:Date?
    @Published private(set) var checkingPublishingAccess=false
    @Published private(set) var publishingAccessMessage=""
    @Published private(set) var generatingChangelog=false
    var busy:Bool {checking || downloading || openingDirectSigner || publishing || generatingChangelog}
    private func resetPublishingAccess() {
        permissionGeneration+=1
        permissionTask?.cancel();permissionTask=nil
        canPublish=false
        permissionCache=nil;permissionFingerprint=nil
        publishingAccessCheckedAt=nil;checkingPublishingAccess=false;publishingAccessMessage=""
    }
    private func rememberPublishingAccess(_ result:PublishingAccessCache.Result,fingerprint:Data) {
        permissionCache=PublishingAccessCache(result:result,checkedAt:ProcessInfo.processInfo.systemUptime)
        permissionFingerprint=fingerprint
        publishingAccessCheckedAt=Date()
        canPublish=result == .allowed
        if !canPublish {invalidatePreparedApproval()}
        switch result {
        case .allowed:publishingAccessMessage="Publishing access verified"
        case .denied:publishingAccessMessage="Publishing access not granted"
        case .unavailable:publishingAccessMessage="Could not verify publishing access"
        }
    }
    func refreshPublishingAccess(force:Bool=false) {
        guard !publishing else{return}
        guard developerAccessGranted,let token=UpdateTokenStore.load(),!token.isEmpty else{resetPublishingAccess();return}
        let fingerprint=Data(SHA256.hash(data:Data(token.utf8)))
        if permissionFingerprint != fingerprint {resetPublishingAccess()}
        if !force {
            if permissionTask != nil{return}
            if let permissionCache,permissionCache.isFresh(at:ProcessInfo.processInfo.systemUptime){return}
        }
        resetPublishingAccess()
        permissionFingerprint=fingerprint
        checkingPublishingAccess=true
        let generation=permissionGeneration
        permissionTask=Task { [weak self] in
            let result:PublishingAccessCache.Result
            do {result=try await ActionsUpdateCheck.canPublish(token:token) ? .allowed : .denied}
            catch {result = .unavailable}
            guard let self,!Task.isCancelled,self.permissionGeneration==generation,
                  self.developerAccessGranted,UpdateTokenStore.load()==token else{return}
            self.rememberPublishingAccess(result,fingerprint:fingerprint)
            self.checkingPublishingAccess=false
            self.permissionTask=nil
        }
    }
    func generateChangelog(version:String,type:PublicReleaseType,onReady:@escaping @MainActor (String)->Void) {
        guard !busy,developerAccessGranted,canPublish,let token=UpdateTokenStore.load(),!token.isEmpty else{return}
        let generation=readGeneration
        generatingChangelog=true
        publishMessage=""
        Task { [weak self] in
            guard let self else{return}
            defer{self.generatingChangelog=false}
            do {
                let notes=try await ActionsUpdateCheck.generateChangelog(version:version,type:type,token:token)
                guard self.developerAccessGranted,self.readGeneration==generation,UpdateTokenStore.load()==token else{return}
                onReady(notes)
            } catch {
                self.publishMessage=error is WorkerError ? error.localizedDescription : "Could not generate changelog. Enter notes manually or try again."
            }
        }
    }
    // Poll only the run returned by our authenticated dispatch. No automatic
    // retry of a mutation, no selection of a recent or similarly named run.
    private func waitForPublishingRun(_ runID:Int64,job:String,token:String,generation:Int,live:Bool=false)async throws {
        for _ in 0..<180 {
            try Task.checkCancellation()
            guard readGeneration==generation,UpdateTokenStore.load()==token else{throw CancellationError()}
            await refreshReadAccess()
            guard readGeneration==generation,developerAccessGranted,UpdateTokenStore.load()==token else{throw CancellationError()}
            let state=try await ActionsUpdateCheck.publishingRunState(runID:runID,requiredJob:job,token:token,live:live)
            guard readGeneration==generation,developerAccessGranted,UpdateTokenStore.load()==token else{throw CancellationError()}
            switch state {
            case .queued:publishMessage="Publishing workflow queued."
            case .running:publishMessage="Publishing workflow running."
            case .passed:return
            case .failed:throw WorkerError.invalid("Publishing workflow failed or was cancelled.")
            }
            try await Task.sleep(for:.seconds(10))
        }
        throw WorkerError.invalid("Could not confirm the release request. Check GitHub Actions before retrying.")
    }
    func publish(_ type:PublicReleaseType,draft:PublicPublishingDraft,preview:Bool,prepare:Bool=false) {
        guard !busy,developerAccessGranted,canPublish,preview != prepare else{return}
        guard let token=UpdateTokenStore.load(),!token.isEmpty else{resetPublishingAccess();return}
        guard permissionFingerprint==Data(SHA256.hash(data:Data(token.utf8))) else{resetPublishingAccess();refreshPublishingAccess();return}
        // The real dispatch is itself an authenticated Actions write request.
        // Never trust a cached permission to bypass GitHub authorization.
        if prepare {preparedUpdate=nil;preparedIPA=nil;invalidatePreparedApproval()}
        publishingRunID=nil
        let generation=readGeneration
        publishing=true;publishMessage=preview ? "Requesting publishing preview…" : "Preparing public IPA…"
        Task { [weak self] in
            guard let self else{return}
            defer{self.publishing=false}
            do {
                let run=try await ActionsUpdateCheck.dispatchPublicRelease(type,draft:draft,preview:preview,prepare:prepare,token:token)
                guard self.readGeneration==generation,self.developerAccessGranted,UpdateTokenStore.load()==token else{return}
                self.publishingRunID=run
                if prepare {self.rememberPreparation(run)}
                self.rememberPublishingAccess(.allowed,fingerprint:Data(SHA256.hash(data:Data(token.utf8))))
                try await self.waitForPublishingRun(run,job:preview ? "publishing-preview" : "publishing-rehearsal",token:token,generation:generation)
                if prepare {
                    let prepared=try await ActionsUpdateCheck.preparedUpdate(runID:run,token:token)
                    guard self.readGeneration==generation,self.developerAccessGranted,UpdateTokenStore.load()==token else{return}
                    guard prepared.version==draft.version,
                          (prepared.tag=="v"+draft.version.version)==(type == .stable) else {
                        throw WorkerError.invalid("Invalid prepared IPA metadata.")
                    }
                    self.preparedUpdate=prepared
                    self.publishMessage="Prepared IPA verified. Download and test the exact IPA."
                } else {
                    self.publishMessage="Publishing preview completed."
                }
            } catch {
                self.publishMessage=error is WorkerError ? error.localizedDescription : "Could not confirm the release request. Check GitHub Actions before retrying."
                // A rejected candidate request is not proof of revoked publishing permission.
                self.tokenMessage=self.publishMessage
            }
        }
    }
    func loadPreparedUpdate(runID:Int64,track:Bool=false) {
        guard !busy,developerAccessGranted,canPublish,runID>0,
              let token=UpdateTokenStore.load(),permissionFingerprint==Data(SHA256.hash(data:Data(token.utf8))) else{return}
        preparedUpdate=nil;preparedIPA=nil;invalidatePreparedApproval();publishing=true;publishMessage=""
        let generation=readGeneration
        Task { [weak self] in
            guard let self else{return}
            defer{self.publishing=false}
            do {
                if track {
                    self.publishingRunID=runID
                    try await self.waitForPublishingRun(runID,job:"publishing-rehearsal",token:token,generation:generation)
                }
                let prepared=try await ActionsUpdateCheck.preparedUpdate(runID:runID,token:token)
                guard self.developerAccessGranted,self.readGeneration==generation,UpdateTokenStore.load()==token else{return}
                self.preparedUpdate=prepared
                self.rememberPreparation(runID)
                self.publishMessage="Prepared IPA verified. Download and test the exact IPA."
            } catch {
                self.publishMessage=error is WorkerError ? error.localizedDescription : "Invalid prepared IPA metadata."
            }
        }
    }
    func verifyPreparedUpdate(_ prepared:PreparedPublicUpdate,signature:String) {
        guard !busy,developerAccessGranted,canPublish,preparedUpdate==prepared,
              let token=UpdateTokenStore.load(),permissionFingerprint==Data(SHA256.hash(data:Data(token.utf8))) else{return}
        guard prepared.verifiesWithBundledKeys(signature:signature) else {
            publishMessage="Invalid update signature.";return
        }
        invalidatePreparedApproval();publishing=true;publishMessage="";publishingRunID=nil
        let generation=readGeneration
        Task { [weak self] in
            guard let self else{return}
            defer{self.publishing=false}
            do {
                let run=try await ActionsUpdateCheck.dispatchSignedPromotionCheck(runID:prepared.runID,signature:signature,token:token)
                guard self.developerAccessGranted,self.readGeneration==generation,UpdateTokenStore.load()==token else{return}
                self.publishingRunID=run
                try await self.waitForPublishingRun(run,job:"promotion-check",token:token,generation:generation)
                let result=try await ActionsUpdateCheck.signedPromotionResult(prepared:prepared,signature:signature,checkRunID:run,token:token)
                guard self.preparedUpdate==prepared,self.developerAccessGranted,self.readGeneration==generation,UpdateTokenStore.load()==token else{return}
                self.signedPreflight=result
                self.publishMessage="Signed promotion preflight passed. Nothing was published."
            } catch {
                self.publishMessage=error is WorkerError ? error.localizedDescription : "Could not confirm the release request. Check GitHub Actions before retrying."
            }
        }
    }
    func downloadPreparedIPA(_ prepared:PreparedPublicUpdate) {
        guard !busy,developerAccessGranted,canPublish,preparedUpdate==prepared,
              let token=UpdateTokenStore.load(),permissionFingerprint==Data(SHA256.hash(data:Data(token.utf8))) else{return}
        preparedIPA=nil;approvedPreflight=nil;downloading=true;downloadProgress=nil;publishMessage="Downloading IPA…"
        let generation=readGeneration
        downloadTask=Task { [weak self] in
            guard let self else{return}
            defer{self.downloading=false;self.downloadTask=nil}
            do {
                let build=try await ActionsUpdateCheck.preparedDownloadBuild(prepared,token:token)
                let file=try await UpdateIPADownload.fetch(build:build,token:token,progress:{[weak self] fraction in
                    await MainActor.run {
                        guard let self,self.downloading else{return}
                        self.downloadProgress=fraction
                        self.publishMessage=fraction==1 ? "Verifying IPA…" : "Downloading IPA…"
                    }
                })
                await self.refreshReadAccess()
                guard self.developerAccessGranted,self.readGeneration==generation,
                      UpdateTokenStore.load()==token,self.preparedUpdate==prepared,!Task.isCancelled else{return}
                self.preparedIPA=file.file
                self.publishMessage="Prepared IPA verified. Download and test the exact IPA."
            } catch {
                self.publishMessage=Task.isCancelled ? "Download cancelled." : (error is WorkerError ? error.localizedDescription : "Unable to download IPA. Check your connection or browse GitHub builds.")
            }
        }
    }
    func approveTestedIPA(_ prepared:PreparedPublicUpdate,signature:String) {
        guard !busy,developerAccessGranted,canPublish,preparedUpdate==prepared,
              let result=signedPreflight,result.matches(prepared,signature:signature),
              let file=preparedIPA,let token=UpdateTokenStore.load(),
              permissionFingerprint==Data(SHA256.hash(data:Data(token.utf8))) else{return}
        approvedPreflight=nil;publishing=true
        let generation=readGeneration
        Task { [weak self] in
            guard let self else{return}
            defer{self.publishing=false}
            do {
                // Files exports are editable. Recheck the exact original bytes
                // and package identity immediately before recording approval.
                try await Task.detached(priority:.utility) {
                    let info=try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                    guard info.isRegularFile==true,info.isSymbolicLink != true,
                          Int64(info.fileSize ?? 0)==prepared.size else{
                        throw WorkerError.invalid("Invalid prepared IPA metadata.")
                    }
                    let data=try Data(contentsOf:file,options:.mappedIfSafe)
                    guard Int64(data.count)==prepared.size,
                          SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined()==prepared.sha256 else{
                        throw WorkerError.invalid("Invalid prepared IPA metadata.")
                    }
                    _=try SaveOwner.validateRawUpdateIPA(data,expected:prepared.version)
                }.value
                guard self.developerAccessGranted,self.canPublish,self.readGeneration==generation,
                      UpdateTokenStore.load()==token,self.preparedUpdate==prepared,self.signedPreflight==result else{return}
                self.approvedPreflight=result
                self.publishMessage="Exact tested IPA approved."
            } catch {
                self.publishMessage=error is WorkerError ? error.localizedDescription : "Invalid prepared IPA metadata."
            }
        }
    }
    private func completePublicPromotion(_ attempt:PublicPromotionAttempt,token:String,generation:Int)async throws {
        guard let run=attempt.workflowRunID,let prepared=attempt.prepared else{
            throw WorkerError.invalid("Previous publication must be reconciled in GitHub Actions.")
        }
        publishingRunID=run
        try await waitForPublishingRun(run,job:"ipa-release",token:token,generation:generation,live:true)
        try await ActionsUpdateCheck.verifyPublishedRelease(prepared,signature:attempt.signature)
        guard developerAccessGranted,readGeneration==generation,UpdateTokenStore.load()==token else{throw CancellationError()}
        var verified=attempt
        verified.verified=true
        try PublicPromotionJournal.save(verified)
        publicationAttempt=verified
        invalidatePreparedApproval()
        publishMessage="Public release verified."
    }
    func pushPublicUpdate(_ result:SignedPreparedPreflight,confirmation:String) {
        let prepared=result.prepared
        guard !busy,developerAccessGranted,canPublish,approvedPreflight==result,signedPreflight==result,
              preparedUpdate==prepared,canStartPublication(prepared),
              confirmation=="PUBLISH "+prepared.sha256,let file=preparedIPA,
              let token=UpdateTokenStore.load(),permissionFingerprint==Data(SHA256.hash(data:Data(token.utf8))) else{return}
        publishing=true;publishMessage="";publishingRunID=nil
        let generation=readGeneration
        Task { [weak self] in
            guard let self else{return}
            defer{self.publishing=false}
            do {
                // Re-read the local export and exact server preflight. The
                // owner-controlled variable and main ancestry must both pass.
                try await Task.detached(priority:.utility) {
                    let info=try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                    guard info.isRegularFile==true,info.isSymbolicLink != true,Int64(info.fileSize ?? 0)==prepared.size else{
                        throw WorkerError.invalid("Invalid prepared IPA metadata.")
                    }
                    let bytes=try Data(contentsOf:file,options:.mappedIfSafe)
                    guard Int64(bytes.count)==prepared.size,
                          SHA256.hash(data:bytes).map({String(format:"%02x",$0)}).joined()==prepared.sha256 else{
                        throw WorkerError.invalid("Invalid prepared IPA metadata.")
                    }
                    _=try SaveOwner.validateRawUpdateIPA(bytes,expected:prepared.version)
                }.value
                try await ActionsUpdateCheck.verifyLivePromotionReadiness(result,token:token)
                await self.refreshReadAccess()
                guard self.developerAccessGranted,self.canPublish,self.readGeneration==generation,
                      UpdateTokenStore.load()==token,self.approvedPreflight==result,self.signedPreflight==result,
                      self.preparedUpdate==prepared,self.canStartPublication(prepared) else{return}
                // Fail closed before the POST. If its receipt is lost, the
                // journal remains locked and requires human reconciliation.
                if let existing=try PublicPromotionJournal.load(),
                   !existing.verified || existing.prepared?.runID==prepared.runID {
                    throw WorkerError.invalid("Previous publication must be reconciled in GitHub Actions.")
                }
                var attempt=PublicPromotionAttempt(metadata:prepared.metadata,signature:result.signature,
                    checkRunID:result.checkRunID,workflowRunID:nil,verified:false)
                try PublicPromotionJournal.save(attempt)
                self.publicationAttempt=attempt
                let run=try await ActionsUpdateCheck.dispatchPublicPromotion(result,confirmation:confirmation,token:token)
                attempt.workflowRunID=run
                try PublicPromotionJournal.save(attempt)
                self.publicationAttempt=attempt
                try await self.completePublicPromotion(attempt,token:token,generation:generation)
            } catch {
                self.publishMessage=error is WorkerError ? error.localizedDescription : "Could not confirm the release request. Check GitHub Actions before retrying."
                self.invalidatePreparedApproval()
            }
        }
    }
    func checkPublicationResult() {
        guard !busy,developerAccessGranted,canPublish,let attempt=publicationAttempt,!attempt.verified,
              attempt.workflowRunID != nil,let token=UpdateTokenStore.load(),
              permissionFingerprint==Data(SHA256.hash(data:Data(token.utf8))) else{return}
        publishing=true;publishMessage=""
        let generation=readGeneration
        Task { [weak self] in
            guard let self else{return}
            defer{self.publishing=false}
            do {try await self.completePublicPromotion(attempt,token:token,generation:generation)}
            catch {self.publishMessage=error is WorkerError ? error.localizedDescription : "Could not confirm the release request. Check GitHub Actions before retrying."}
        }
    }
    func setActions(_ enabled:Bool) {
        setUpdateSource(enabled ? (actionsChannel == .candidate ? .candidate : .main) : .publicReleases)
    }
    func setUpdateSource(_ source:UpdateSource) {
        guard !busy else{return}
        guard source == .publicReleases || developerAccessGranted else{return}
        if source != .publicReleases {
            actionsChannel=source == .candidate ? .candidate : .main
            UserDefaults.standard.set(actionsChannel.rawValue,forKey:"updateActionsChannel")
        }
        prefersActions=source != .publicReleases
        UserDefaults.standard.set(prefersActions,forKey:"updateUseActions")
        check()
    }
    func saveToken(_ input:String)->Bool {
        guard !busy,developerUpdatesEnabled else{return false}
        tokenConfirmationTask?.cancel();tokenConfirmationTask=nil
        let value=input.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty,value.utf8.count<=512,value.utf8.allSatisfy({(33...126).contains($0)}) else{tokenMessage="Enter a valid GitHub token.";return false}
        do {
            try UpdateTokenStore.save(value)
            resetReadAccess()
            hasLegacyToken=true;showTokenSavedConfirmation()
            try? UpdateTokenStore.remove(publishing:true)
            publishMessage=""
            prefersActions=true
            UserDefaults.standard.set(true,forKey:"updateUseActions")
            Task {
                await refreshReadAccess(force:true)
                if !busy {check()}
            }
            return true
        } catch {tokenMessage="Could not save GitHub token.";return false}
    }
    @Published private(set) var checking=false
    @Published private var cachedLatest:AvailableAppBuild?
    var latest:AvailableAppBuild? {
        if cachedLatest?.isActionsArtifact==true && !developerAccessGranted {return nil}
        return cachedLatest
    }
    @Published private(set) var message=""
    @Published private(set) var lastChecked:Date?
    @Published private(set) var downloading=false
    @Published private(set) var downloadProgress:Double?
    @Published private var downloadedIPA:UpdateIPADownload.Receipt?
    private var downloadedRunID:Int64?
    private var downloadedArtifactID:Int64?
    @Published private(set) var downloadMessage=""
    @Published private(set) var openingDirectSigner=false
    @Published private(set) var signerMessage=""
    private var downloadTask:Task<Void,Never>?
    private var downloadConfirmationTask:Task<Void,Never>?
    private var startupAttempted=false
    private var lastAutomaticCheck:TimeInterval?
    private var task:Task<Void,Never>?
    private var confirmedDevBuildKey:String? {
        UserDefaults.standard.string(forKey:"confirmedInstalledDevBuild")
    }
    private func installedBuildKey(_ build:AppBuildVersion)->String {
        "\(build.version):\(build.build)"
    }
    var installedReleaseStatus:InstalledReleaseStatus {
        let status=InstalledReleaseStatus.resolve(installed:AppBuild.installed,latest:latest)
        if status == .unknown,let installed=AppBuild.installed,
           confirmedDevBuildKey == installedBuildKey(installed) {
            return .devBuild
        }
        return status
    }
    var installedVersionColor:Color {
        switch installedReleaseStatus {
        case .outdated:return .red
        case .current:return .green
        case .prerelease,.devBuild,.newerUnpublished:return .yellow
        case .unknown:return .secondary
        }
    }
    var updateAvailable:Bool {
        guard let latest,let installed=AppBuild.installed else{return false}
        return latest.isNewer(than:installed)
    }
    func checkOnStartup() {
        if !startupAttempted {
            startupAttempted=true
            // Retire the old separate credential; never replace the selected update token.
            try? UpdateTokenStore.remove(publishing:true)
        }
        guard !busy else{return}
        let now=ProcessInfo.processInfo.systemUptime
        if let lastAutomaticCheck,now-lastAutomaticCheck<900 {return}
        lastAutomaticCheck=now
        check()
    }
    func removeLegacyToken() {
        guard !busy else{return}
        do {
            try UpdateTokenStore.remove()
            resetReadAccess()
            hasLegacyToken=false
            resetPublishingAccess()
            try? UpdateTokenStore.remove(publishing:true)
            publishMessage=""
            tokenMessage="GitHub token removed."
            setActions(false)
        } catch {message=error.localizedDescription}
    }
    func localIPA(for build:AvailableAppBuild)->URL? {
        guard !build.isActionsArtifact || developerAccessGranted else{return nil}
        guard downloadedRunID==build.runID,downloadedArtifactID==build.artifactID,
              let file=downloadedIPA?.file,FileManager.default.isReadableFile(atPath:file.path) else{return nil}
        return file
    }
    func openSigningApp(_ build:AvailableAppBuild,open:@escaping @MainActor (URL)->Void) {
        guard !busy,(!build.isActionsArtifact || developerAccessGranted) else{return}
        guard localIPA(for:build) != nil,let receipt=downloadedIPA else {
            download(build,onReady:open)
            return
        }
        // Files/Finder can change Documents after a download was verified.
        downloading=true;downloadProgress=nil;downloadMessage="Verifying IPA…"
        downloadTask=Task { [weak self] in
            guard let self else{return}
            defer{self.downloading=false;self.downloadTask=nil}
            do {
                try await BlockingIO.run {try receipt.verify()}
                try Task.checkCancellation()
                guard !build.isActionsArtifact || self.developerAccessGranted else{return}
                self.downloadMessage=""
                open(receipt.file)
            } catch is CancellationError {
                self.downloadMessage="Download cancelled."
            } catch {
                self.downloadedIPA=nil
                self.downloadMessage="Unable to verify the saved IPA. Download it again before sharing or opening a signer."
            }
        }
    }
    func download(_ build:AvailableAppBuild,onReady:(@MainActor (URL)->Void)?=nil) {
        guard !busy,(!build.isActionsArtifact || developerAccessGranted) else{return}
        downloadConfirmationTask?.cancel();downloadConfirmationTask=nil
        downloading=true;downloadProgress=nil;downloadedIPA=nil
        signerMessage=""
        downloadedRunID=nil;downloadedArtifactID=nil
        downloadMessage="Connecting to GitHub…"
        downloadTask=Task { [weak self] in
            guard let self else{return}
            defer{self.downloading=false;self.downloadTask=nil}
            do {
                let file=try await UpdateIPADownload.fetch(build:build,token:build.isActionsArtifact ? UpdateTokenStore.load() : nil,progress:{[weak self] fraction in
                    await MainActor.run {
                        guard let self,self.downloading else{return}
                        self.downloadProgress=fraction
                        self.downloadMessage=fraction==1 ? "Verifying IPA…" : "Downloading IPA…"
                    }
                })
                guard !build.isActionsArtifact || self.developerAccessGranted else{return}
                self.downloadedIPA=file
                self.downloadedRunID=build.runID;self.downloadedArtifactID=build.artifactID
                let confirmation=DeviceCopy.text("IPA saved to Files → GarlicTransfer → Updates.")
                self.downloadMessage=confirmation
                self.downloadConfirmationTask=Task { [weak self] in
                    do {try await Task.sleep(for:.seconds(10))} catch {return}
                    guard let self,!Task.isCancelled,self.downloadMessage==confirmation else{return}
                    self.downloadMessage=""
                    self.downloadConfirmationTask=nil
                }
                if !Task.isCancelled {onReady?(file.file)}
            } catch {
                self.downloadMessage=Task.isCancelled ? "Download cancelled." : (error is WorkerError ? error.localizedDescription : "Unable to download IPA. Check your connection or browse GitHub builds.")
            }
        }
    }
    func cancelDownload(){downloadTask?.cancel()}
    func openDirectSigner(_ build:AvailableAppBuild,liveContainer:Bool=false,open:@escaping @MainActor (URL)->Void) {
        guard !busy else{return}
        guard build.supportsDirectSigner,(!build.isActionsArtifact || developerAccessGranted) else{return}
        let name=liveContainer ? "LiveContainer" : "Feather"
        openingDirectSigner=true;signerMessage="Preparing "+name+" download…"
        Task { [weak self] in
            guard let self else{return}
            defer{self.openingDirectSigner=false}
            do {
                let link:URL
                if build.isActionsArtifact {
                    guard let token=UpdateTokenStore.load(),!token.isEmpty else{throw WorkerError.invalid("Add an Actions read-only token first.")}
                    let raw=try await ActionsUpdateCheck.rawIPAURL(build:build,token:token)
                    link=try liveContainer ? LiveContainerImportLink.make(raw.absoluteString,allowActions:true) : FeatherImportLink.make(raw.absoluteString,allowActions:true)
                } else if liveContainer {link=try await FeatherUpdateDownload.liveContainerLink(build:build)}
                else {link=try await FeatherUpdateDownload.link(build:build)}
                guard !build.isActionsArtifact || self.developerAccessGranted else{return}
                self.signerMessage="Opening "+name+". Confirm its import prompt if shown."
                open(link)
            } catch {
                self.signerMessage=error is WorkerError ? error.localizedDescription : "Could not prepare the "+name+" download. Try again or import the saved IPA from Files."
            }
        }
    }
    func signerUnavailable(liveContainer:Bool=false) {
        let name=liveContainer ? "LiveContainer" : "Feather"
        signerMessage="Could not open "+name+". Check that it is installed, or import the saved IPA from Files."
    }
    func check(forceVerification:Bool=false) {
        guard !busy else{return}
        // Keep the selected source independent of the current verification
        // state. A pending or failed check must not silently select releases.
        let actions=wantsActions
        let channel=actionsChannel
        checking=true;cachedLatest=nil;message=actions ? "Verifying GitHub read access…" : "Checking public releases…"
        task=Task { [weak self] in
            guard let self else{return}
            defer{self.checking=false;self.task=nil}
            do {
                if actions {
                    await self.refreshReadAccess(force:forceVerification)
                    try Task.checkCancellation()
                    guard self.developerAccessGranted else {
                        throw WorkerError.invalid("An authorized GitHub token is required to unlock developer tools.")
                    }
                }
                let generation=self.readGeneration
                let result:AvailableAppBuild?
                if actions {
                    guard let token=UpdateTokenStore.load(),!token.isEmpty else{throw WorkerError.invalid("Add an Actions read-only token first.")}
                    self.message=channel == .main ? "Checking developer builds…" : "Checking GitHub Actions…"
                    result=try await ActionsUpdateCheck.latest(token:token,channel:channel)
                } else {result=try await AppUpdateCheck.latest()}
                try Task.checkCancellation()
                guard !actions || (self.developerAccessGranted && self.readGeneration==generation) else{
                    throw WorkerError.invalid("An authorized GitHub token is required to unlock developer tools.")
                }
                if let result,let installed=AppBuild.installed,result.version==installed {
                    if result.isActionsArtifact {
                        UserDefaults.standard.set(self.installedBuildKey(installed),forKey:"confirmedInstalledDevBuild")
                    } else {
                        UserDefaults.standard.removeObject(forKey:"confirmedInstalledDevBuild")
                    }
                }
                self.cachedLatest=result;self.lastChecked=Date()
                self.message=result == nil ? (actions ? "No eligible Actions build available." : "No public release available yet.") : ""
            } catch is CancellationError {self.message=""}
            catch {
                if !Task.isCancelled {
                    self.message=error is WorkerError ? error.localizedDescription : "Could not check GitHub builds. Check your connection and try again."
                }
            }
        }
    }
}
@MainActor struct AppUpdatesView:View {
    @Environment(\.garlicScreenPalette) private var palette
    @AppStorage("privacyMode") private var privacyMode=false
    @AppStorage("uiLanguage") private var uiLanguage="auto"
    private func localized(_ message:String)->String {AppLocalization.message(message,language:uiLanguage)}
    @ObservedObject var monitor:UpdateMonitor
    @State private var signerConfirmation=false
    @State private var detectedSigners:[DetectedSigner]=[]
    @AppStorage("preferredUpdateSigner") private var preferredSigner=""
    @State private var launchSigner:DetectedSigner?
    @State private var tokenInput=""
    @State private var releaseType:PublicReleaseType = .stable
    @State private var confirmPublish=false
    @State private var publishVersion=AppBuild.installed?.version ?? "0.4.23"
    @State private var publishBuild=String(AppBuild.installed?.build ?? 112)
    private enum PublishingField:Hashable {case version,build,notes}
    @FocusState private var publishingField:PublishingField?
    @State private var releaseNotes=""
    @State private var confirmRegenerateNotes=false
    private func generateNotes() {
        monitor.generateChangelog(version:publishVersion,type:releaseType) {notes in releaseNotes=notes}
    }
    @State private var updateREADME=true
    @State private var previewMultipleBuilds=false
    private var publishingDraft:PublicPublishingDraft? {
        PublicPublishingDraft(version:publishVersion,build:publishBuild,notes:releaseNotes,updateREADME:updateREADME,previewMultipleBuilds:previewMultipleBuilds && releaseType == .stable)
    }
    @State private var useLiveContainer=false
    @State private var handoffFile:URL?
    @State private var handoffRequest=0
    @State private var handoffError=false
    @Environment(\.openURL) private var openURL
    private enum DetectedSigner:String,CaseIterable,Identifiable {
        case feather,livecontainer,sidestore
        case altstore="altstore-classic"
        var id:String {rawValue}
        var name:String {
            switch self {
            case .feather:return "Feather"
            case .livecontainer:return "LiveContainer"
            case .sidestore:return "SideStore"
            case .altstore:return "AltStore Classic"
            }
        }
        var url:URL {URL(string:rawValue+"://")!}
        var direct:Bool {self == .feather || self == .livecontainer}
    }
    private func refreshSigners() {
        detectedSigners=DetectedSigner.allCases.filter{UIApplication.shared.canOpenURL($0.url)}
    }
    private func chooseSigner(_ signer:DetectedSigner,build:AvailableAppBuild) {
        guard UIApplication.shared.canOpenURL(signer.url) else {
            refreshSigners();openNativeSigner(build);return
        }
        if signer.direct && build.supportsDirectSigner {
            useLiveContainer=signer == .livecontainer
            signerConfirmation=true
        } else {launchSigner=signer}
    }
    private func openNativeSigner(_ build:AvailableAppBuild) {
        monitor.openSigningApp(build){file in handoffFile=file;handoffRequest+=1}
    }
    private func openPreferredSigner(_ build:AvailableAppBuild) {
        // A URL scheme opening only proves the signer launched. Developer
        // artifacts should first be verified locally and handed off as files.
        // Explicit signer menu choices retain direct-link support.
        if build.isActionsArtifact {openNativeSigner(build);return}
        refreshSigners()
        if let signer=detectedSigners.first(where:{$0.rawValue==preferredSigner}) ?? (detectedSigners.count==1 ? detectedSigners.first : nil) {
            chooseSigner(signer,build:build)
        } else {openNativeSigner(build)}
    }
    @ViewBuilder private func signerOptions(_ build:AvailableAppBuild)->some View {
        ForEach(detectedSigners){signer in
            Button {chooseSigner(signer,build:build)} label:{
                Label(signer.name,systemImage:preferredSigner==signer.rawValue ? "checkmark.circle.fill" : "arrow.up.right.square")
            }
        }
        Button {openNativeSigner(build)} label:{
            Label("Choose signing app",systemImage:"square.and.arrow.up")
        }
        if !preferredSigner.isEmpty {
            Button("Reset preferred signer"){preferredSigner=""}
        }
    }
    private func signerLabel()->some View {
        HStack {
            Label("Open IPA in signing app",systemImage:"arrow.up.right.square")
            if monitor.openingDirectSigner {Spacer();ProgressView()}
        }
    }
    @ViewBuilder private func signingAppControl(_ build:AvailableAppBuild)->some View {
        if detectedSigners.count==1 || detectedSigners.contains(where:{$0.rawValue==preferredSigner}) {
            Menu {
                signerOptions(build)
            } label:{signerLabel()} primaryAction:{openPreferredSigner(build)}
        } else {
            Menu {
                signerOptions(build)
            } label:{signerLabel()}
        }
    }
    private var installedStatus:InstalledReleaseStatus {monitor.installedReleaseStatus}
    private var installedColor:Color {monitor.installedVersionColor}
    private var statusLabel:String {
        switch installedStatus {
        case .outdated:return "Update available"
        case .prerelease:return "Up to date · Prerelease"
        case .devBuild:return "Up to date · Dev Build"
        case .current:return "You're up to date"
        case .newerUnpublished:return "Installed build is newer than the published release"
        case .unknown:return "Version status unavailable"
        }
    }
    private var statusIcon:String {
        switch installedStatus {
        case .outdated:return "arrow.down.circle"
        case .prerelease:return "exclamationmark.circle"
        case .devBuild:return "hammer.circle"
        case .current:return "checkmark.circle"
        case .unknown,.newerUnpublished:return "info.circle"
        }
    }
    private var updateSourcePicker:some View {
        Picker("Source",selection:Binding(get:{monitor.selectedSource},set:{monitor.setUpdateSource($0)})) {
            Text("Public releases").tag(UpdateMonitor.UpdateSource.publicReleases)
            Text("Developer").tag(UpdateMonitor.UpdateSource.main)
            Text("Release Candidate").tag(UpdateMonitor.UpdateSource.candidate)
        }.disabled(monitor.busy)
    }
    var body:some View {
        List {
            Group {
            if monitor.developerUpdatesEnabled {
            Section("Developer updates") {
                HStack(spacing:8) {
                        Text("Developer mode")
                        Spacer(minLength:8)
                        HStack(spacing:5) {
                            Image(systemName:monitor.developerAccessGranted ? "lock.open.fill" : "lock.fill")
                            Text(LocalizedStringKey(monitor.developerAccessGranted ? "Open" : "Locked"))
                        }.foregroundStyle(monitor.developerAccessGranted ? Color.green : Color.secondary).fixedSize(horizontal:true,vertical:true)
                    }.frame(minHeight:24).accessibilityElement(children:.combine)
                if monitor.developerAccessGranted {
                    updateSourcePicker
                } else if monitor.checkingReadAccess {
                    ProgressView("Verifying GitHub read access…").garlicFont(.caption)
                } else {
                    Text("An authorized GitHub token is required to unlock developer tools.").garlicFont(.caption).foregroundStyle(.secondary)
                }
                if monitor.developerAccessGranted {
                    Label("GitHub access verified",systemImage:"checkmark.circle.fill").foregroundStyle(Color.green)
                }
                SecureField(monitor.hasLegacyToken ? "Replace GitHub token" : "GitHub token",text:$tokenInput)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(monitor.busy)
                Button("Save token") {
                    if monitor.saveToken(tokenInput) {tokenInput=""}
                }.disabled(tokenInput.isEmpty || monitor.busy)
                if monitor.hasLegacyToken {
                    Button("Remove token",role:.destructive){monitor.removeLegacyToken()}.disabled(monitor.busy)
                }
                if !monitor.tokenMessage.isEmpty {Text(localized(monitor.tokenMessage)).garlicFont(.caption).foregroundStyle(.secondary)}
                Button("Hide developer menu") {
                    tokenInput=""
                    monitor.hideDeveloperUpdates()
                }.disabled(monitor.busy)
            }
            if monitor.developerAccessGranted && monitor.canPublish {
            Section("Public publishing") {
                if monitor.hasLegacyToken {
                    if monitor.checkingPublishingAccess {
                        HStack {Text("Checking publishing access…");Spacer();ProgressView()}
                            .garlicFont(.caption).foregroundStyle(.secondary)
                    } else if !monitor.publishingAccessMessage.isEmpty {
                        Label(localized(monitor.publishingAccessMessage),systemImage:monitor.canPublish ? "checkmark.shield" : "info.circle")
                            .garlicFont(.caption).foregroundStyle(monitor.canPublish ? Color.green : Color.secondary)
                    }
                }
                if monitor.canPublish {
                Picker("Release type",selection:$releaseType) {
                    Text("Stable").tag(PublicReleaseType.stable)
                    Text("Prerelease").tag(PublicReleaseType.prerelease)
                }.disabled(monitor.busy)
                TextField("Version",text:$publishVersion).keyboardType(.decimalPad).autocorrectionDisabled().focused($publishingField,equals:.version).disabled(monitor.busy)
                TextField("Build number",text:$publishBuild).keyboardType(.numberPad).focused($publishingField,equals:.build).disabled(monitor.busy)
                Text("Release notes").garlicFont(.caption).foregroundStyle(.secondary)
                Button {
                    if releaseNotes.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {generateNotes()}
                    else {confirmRegenerateNotes=true}
                } label:{
                    HStack {
                        Label("Generate changelog",systemImage:"text.badge.plus")
                        if monitor.generatingChangelog {Spacer();ProgressView()}
                    }
                }.disabled(monitor.busy || publishVersion.isEmpty)
                    .confirmationDialog("Replace current release notes?",isPresented:$confirmRegenerateNotes,titleVisibility:.visible) {
                        Button("Generate changelog"){generateNotes()}
                        Button("Cancel",role:.cancel){}
                    }
                TextEditor(text:$releaseNotes).frame(minHeight:140).focused($publishingField,equals:.notes).disabled(monitor.busy)
                if publishingField != nil {
                    Button {publishingField=nil} label:{Label("Dismiss keyboard",systemImage:"keyboard.chevron.compact.down")}
                }
                Text("Edit generated notes before previewing or preparing. Leaving notes blank generates them during the workflow.").garlicFont(.caption).foregroundStyle(.secondary)
                Toggle("Automatically update README changelog",isOn:$updateREADME).disabled(monitor.busy)
                if releaseType == .stable {
                    Toggle("Simulate multiple builds",isOn:$previewMultipleBuilds).disabled(monitor.busy)
                }
                if publishingDraft == nil {
                    Text("Enter a valid version and build number; notes must be under 4000 bytes.").garlicFont(.caption).foregroundStyle(.orange)
                }
                Button {
                    if let draft=publishingDraft {monitor.publish(releaseType,draft:draft,preview:true)}
                } label:{
                    HStack {
                        Label("Preview public update",systemImage:"doc.text.magnifyingglass")
                        if monitor.publishing {Spacer();ProgressView()}
                    }
                }.disabled(monitor.busy || publishingDraft == nil)
                Button {confirmPublish=true} label:{Label("Prepare public IPA",systemImage:"shippingbox")}
                    .disabled(monitor.busy || publishingDraft == nil || (releaseType == .stable && previewMultipleBuilds))
                    .confirmationDialog("Prepare a public IPA?",isPresented:$confirmPublish,titleVisibility:.visible) {
                        Button("Prepare public IPA") {
                            if let draft=publishingDraft {monitor.publish(releaseType,draft:draft,preview:false,prepare:true)}
                        }
                        Button("Cancel",role:.cancel){}
                    } message:{
                        Text("Build the selected version and build number and rehearse publishing. No release, tag or README will be changed.")
                    }
                PreparedPublishingControls(monitor:monitor)
                    .onChange(of:publishVersion){_,_ in monitor.invalidatePreparedApproval()}
                    .onChange(of:publishBuild){_,_ in monitor.invalidatePreparedApproval()}
                    .onChange(of:releaseNotes){_,_ in monitor.invalidatePreparedApproval()}
                    .onChange(of:releaseType){_,_ in monitor.invalidatePreparedApproval()}
                    .onChange(of:updateREADME){_,_ in monitor.invalidatePreparedApproval()}
                if !monitor.publishMessage.isEmpty {Text(localized(monitor.publishMessage)).garlicFont(.caption).foregroundStyle(.secondary)}
                Link(destination:URL(string:monitor.publishingRunID.map{"https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/\($0)"} ?? "https://github.com/jxz4y/GarlicTransfer-iOS/actions/workflows/ios.yml")!){Label("View publishing progress",systemImage:"safari")}
                if monitor.publishing {ProgressView()}
                }
            }
            }
            }
            Section("Version") {
                LabeledContent("Installed") {
                    Text(AppBuild.display).foregroundStyle(installedColor)
                }
                .frame(maxWidth:.infinity,alignment:.leading)
                .contentShape(Rectangle())
                .onTapGesture(count:7) {monitor.unlockDeveloperUpdates()}
                // When the developer menu is hidden, authorized users can
                // still select an update source here. The open developer
                // menu already contains this picker; do not duplicate it.
                if !monitor.developerUpdatesEnabled && monitor.developerAccessGranted {
                    updateSourcePicker
                } else if !monitor.developerUpdatesEnabled && monitor.hasLegacyToken {
                    LabeledContent("Source") {
                        Text(LocalizedStringKey(monitor.selectedSource.label))
                    }
                }
                if let latest=monitor.latest {
                    LabeledContent("Latest available",value:"\(latest.version.version) (\(latest.version.build))")
                    if AppBuild.installed != nil {
                        Label(LocalizedStringKey(statusLabel),systemImage:statusIcon)
                            .foregroundStyle(installedColor)
                    }
                    Button {monitor.download(latest)} label:{
                        Label("Download IPA",systemImage:"arrow.down.to.line")
                    }.disabled(monitor.busy)
                    if monitor.downloading {
                        if let progress=monitor.downloadProgress {ProgressView(value:progress).accessibilityLabel("Downloading IPA…")}
                        else {ProgressView("Downloading IPA…")}
                        Button("Cancel download",role:.cancel){monitor.cancelDownload()}
                    }
                    if !monitor.downloadMessage.isEmpty {Text(localized(privacyMode ? "Hidden in Privacy mode" : monitor.downloadMessage)).garlicFont(.caption).foregroundStyle(.secondary)}
                    signingAppControl(latest).disabled(monitor.busy)
                    .confirmationDialog(useLiveContainer ? "Import in LiveContainer?" : "Download in Feather?",isPresented:$signerConfirmation,titleVisibility:.visible) {
                        Button(LocalizedStringKey(useLiveContainer ? "Open in LiveContainer" : "Open in Feather")) {
                            let live=useLiveContainer
                            monitor.openDirectSigner(latest,liveContainer:live){url in
                                openURL(url){accepted in
                                    Task { @MainActor in
                                        if accepted {preferredSigner=live ? "livecontainer" : "feather"}
                                        else {monitor.signerUnavailable(liveContainer:live)}
                                    }
                                }
                            }
                        }
                        Button("Cancel",role:.cancel){}
                    } message:{
                        Text(LocalizedStringKey(useLiveContainer ? "LiveContainer will receive a temporary IPA download link. Preserve your guest app data when updating. LiveContainer runtime compatibility is unverified." : "Feather will receive a temporary IPA download link. Only install trusted builds."))
                    }
                    .confirmationDialog("Open signing app?",isPresented:Binding(get:{launchSigner != nil},set:{if !$0 {launchSigner=nil}}),titleVisibility:.visible,presenting:launchSigner) { signer in
                        Button("Download IPA and open signer") {
                            launchSigner=nil
                            monitor.openSigningApp(latest){file in
                                openURL(signer.url){accepted in
                                    Task { @MainActor in
                                        if accepted {preferredSigner=signer.rawValue}
                                        else {handoffFile=file;handoffRequest+=1;refreshSigners()}
                                    }
                                }
                            }
                        }
                        Button("Cancel",role:.cancel){launchSigner=nil}
                    } message:{_ in
                        Text("The verified IPA will be saved to Files. Import it from GarlicTransfer → Updates in your signing app.")
                    }
                    if !monitor.signerMessage.isEmpty {Text(localized(privacyMode ? "Hidden in Privacy mode" : monitor.signerMessage)).garlicFont(.caption).foregroundStyle(.secondary)}
                    if monitor.localIPA(for:latest) != nil {
                        Button {openNativeSigner(latest)} label:{Label("Share IPA",systemImage:"square.and.arrow.up")}
                            .disabled(monitor.busy)
                    }
                    Link(destination:latest.page){Label(LocalizedStringKey(latest.isActionsArtifact ? "View build on GitHub" : "View release on GitHub"),systemImage:"safari")}
                }
                Button {
                    monitor.check(forceVerification:true)
                } label:{
                    HStack {
                        Label("Check for Updates",systemImage:"arrow.triangle.2.circlepath")
                        if monitor.checking {Spacer();ProgressView()}
                    }
                }.disabled(monitor.busy)
                if let date=monitor.lastChecked {
                    Text(localized("Last checked: ")+date.formatted(date:.abbreviated,time:.shortened)).garlicFont(.caption).foregroundStyle(.secondary)
                }
                if !monitor.message.isEmpty {Text(localized(privacyMode ? "Hidden in Privacy mode" : monitor.message)).garlicFont(.caption).foregroundStyle(.secondary)}
            }
            }.listRowBackground(palette.card)
        }.garlicListBackground(palette.background).navigationTitle("Updates")
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement:.keyboard) {
                if publishingField != nil {
                    Spacer()
                    Button("Done"){publishingField=nil}
                }
            }
        }
        .onAppear {
            refreshSigners()
            monitor.check()
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didBecomeActiveNotification)){_ in refreshSigners()}
        .background {
            IPADocumentHandoff(file:handoffFile,request:handoffRequest,onUnavailable:{handoffError=true})
                .allowsHitTesting(false)
        }
        .alert("No signing app available",isPresented:$handoffError) {
            Button("OK",role:.cancel){}
        } message:{
            Text(LocalizedStringKey(DeviceCopy.text("Use Share IPA or import the downloaded file directly inside your signing app from Files → GarlicTransfer → Updates.")))
        }
    }
}


private struct UpdateSigningDocument:FileDocument {
    static var readableContentTypes:[UTType] { [.plainText] }
    let data:Data
    init(data:Data){self.data=data}
    init(configuration:ReadConfiguration)throws {
        guard let data=configuration.file.regularFileContents,data.count<=4096 else{throw WorkerError.invalid("Invalid prepared IPA metadata.")}
        self.data=data
    }
    func fileWrapper(configuration:WriteConfiguration)throws->FileWrapper {FileWrapper(regularFileWithContents:data)}
}

@MainActor private struct PreparedPublishingControls:View {
    @ObservedObject var monitor:UpdateMonitor
    @State private var runInput=""
    @State private var signature=""
    @State private var confirmTestedIPA=false
    @State private var publicationConfirmation=""
    @State private var confirmLivePublication=false
    @State private var exporting=false
    @State private var exportError=false
    @State private var document=UpdateSigningDocument(data:Data())
    private var runID:Int64? {
        guard let run=Int64(runInput),run>0,String(run)==runInput else{return nil}
        return run
    }
    private var cleanSignature:String {signature.trimmingCharacters(in:.whitespacesAndNewlines)}
    var body:some View {
        Group {
            Text("Prepared release").garlicFont(.headline)
            if monitor.publicationJournalInvalid || monitor.publicationAttempt?.verified==false {
                Text("Previous publication must be reconciled in GitHub Actions.").garlicFont(.caption).foregroundStyle(.secondary)
                if monitor.publicationAttempt?.workflowRunID != nil {
                    Button("Check publication result"){monitor.checkPublicationResult()}.disabled(monitor.busy)
                }
                Link(destination:URL(string:monitor.publicationAttempt?.workflowRunID.map{"https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/\($0)"} ?? "https://github.com/jxz4y/GarlicTransfer-iOS/actions/workflows/promote-public.yml")!){Label("View publishing progress",systemImage:"safari")}
            } else if monitor.publicationAttempt?.verified==true {
                Label("Public release verified.",systemImage:"checkmark.circle").foregroundStyle(.green)
            }
            TextField("Prepared run ID",text:$runInput)
                .keyboardType(.numberPad).autocorrectionDisabled().disabled(monitor.busy)
            Button {
                guard let runID else{return}
                signature="";monitor.loadPreparedUpdate(runID:runID)
            } label:{Label("Load prepared IPA",systemImage:"shippingbox")}
                .disabled(monitor.busy || runID==nil)
            if let prepared=monitor.preparedUpdate,prepared.runID==runID {
                LabeledContent("Version",value:prepared.version.version+" ("+String(prepared.version.build)+")")
                LabeledContent("SHA-256") {
                    Text(prepared.sha256).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                }
                Link(destination:prepared.runPage){Label("View prepared IPA",systemImage:"safari")}
                Button {monitor.downloadPreparedIPA(prepared)} label:{Label("Download IPA",systemImage:"arrow.down.circle")}
                    .disabled(monitor.busy)
                if let file=monitor.preparedIPA {
                    ShareLink(item:file){Label("Share IPA",systemImage:"square.and.arrow.up")}
                        .disabled(monitor.busy)
                }
                if monitor.downloading {
                    if let fraction=monitor.downloadProgress {ProgressView(value:fraction)} else {ProgressView()}
                    Button("Cancel download"){monitor.cancelDownload()}
                }
                Button {
                    document=UpdateSigningDocument(data:prepared.metadata)
                    exportError=false;exporting=true
                } label:{Label("Export signing file",systemImage:"square.and.arrow.up")}
                    .disabled(monitor.busy)
                if exportError {Text("Could not export signing file.").foregroundStyle(.red)}
                Text("Sign the exact exported file offline after testing the IPA. Paste only the Base64 signature, never your private key.").garlicFont(.caption).foregroundStyle(.secondary)
                TextField("Ed25519 signature",text:$signature)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(monitor.busy)
                Button {
                    monitor.verifyPreparedUpdate(prepared,signature:cleanSignature)
                } label:{Label("Verify signature and rehearse",systemImage:"checkmark.shield")}
                    .disabled(monitor.busy || cleanSignature.utf8.count != 88)
                if let preflight=monitor.signedPreflight,preflight.matches(prepared,signature:cleanSignature) {
                    Label("Signed preflight verified",systemImage:"checkmark.shield").foregroundStyle(.green)
                    if monitor.approvedPreflight==preflight {
                        Label("Tested IPA approved",systemImage:"checkmark.circle").foregroundStyle(.green)
                        if monitor.canStartPublication(prepared) {
                            Text("Enter PUBLISH followed by the exact SHA-256. The owner must enable live promotion and the prepared source must be on main.").garlicFont(.caption).foregroundStyle(.secondary)
                            TextField("Publication confirmation",text:$publicationConfirmation).textInputAutocapitalization(.never).autocorrectionDisabled().disabled(monitor.busy)
                            Button {confirmLivePublication=true} label:{Label("Push Public Update",systemImage:"arrow.up.circle")}
                                .disabled(monitor.busy || publicationConfirmation != "PUBLISH "+prepared.sha256)
                                .confirmationDialog("Publish this exact IPA?",isPresented:$confirmLivePublication,titleVisibility:.visible) {
                                    Button("Push Public Update",role:.destructive){monitor.pushPublicUpdate(preflight,confirmation:publicationConfirmation)}
                                    Button("Cancel",role:.cancel){}
                                } message:{Text("This requests a public release only if every server-side gate passes.") + Text("\n\n"+prepared.sha256)}
                        }
                    } else {
                        Button {confirmTestedIPA=true} label:{Label("Approve tested IPA",systemImage:"checkmark.seal")}
                            .disabled(monitor.busy || monitor.preparedIPA==nil)
                            .confirmationDialog("Approve this exact tested IPA?",isPresented:$confirmTestedIPA,titleVisibility:.visible) {
                                Button("Approve tested IPA"){monitor.approveTestedIPA(prepared,signature:cleanSignature)}
                                Button("Cancel",role:.cancel){}
                            } message:{Text("Confirm you physically tested the original IPA with this SHA-256. This does not publish anything.") + Text("\n\n"+prepared.sha256)}
                    }
                }
            }
        }
        .fileExporter(isPresented:$exporting,document:document,contentType:.plainText,defaultFilename:"update-signing.txt"){result in
            if case .failure=result {exportError=true}
        }
        .onChange(of:runInput){_,_ in signature="";monitor.invalidatePreparedApproval()}
        .onChange(of:signature){_,_ in publicationConfirmation="";monitor.invalidatePreparedApproval()}
        .onChange(of:monitor.approvedPreflight){_,_ in publicationConfirmation=""}
        .onChange(of:monitor.preparedUpdate){_,value in
            signature=""
            if let value {runInput=String(value.runID)}
        }
        .onAppear {
            if let prepared=monitor.preparedUpdate {runInput=String(prepared.runID)}
            else if let run=monitor.lastPreparationRunID,run>0 {
                runInput=String(run)
                monitor.loadPreparedUpdate(runID:run,track:true)
            }
        }
    }
}

/// The notice only presents metadata from the existing verified public updater.
/// Downloads and signing-app handoffs remain in AppUpdatesView.
@MainActor struct PublicUpdateNoticeView:View {
    let notice:PublicUpdateNotice
    let accent:Color
    let buttonColor:Color
    let buttonLabelColor:Color
    let surface:Color
    let background:Color
    let onViewUpdate:()->Void
    let onLater:()->Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var body:some View {
        ScrollView {
            VStack(spacing:18) {
                Image(systemName:"arrow.down.circle.fill")
                    .font(.system(size:46)).foregroundStyle(accent).accessibilityHidden(true)
                Text("Update available").garlicFont(.title2,weight:.bold)
                    .accessibilityAddTraits(.isHeader)
                Text("A new version of GarlicTransfer is available.")
                    .garlicFont(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                VStack(spacing:12) {
                    LabeledContent("Installed",value:notice.installed.version+" ("+String(notice.installed.build)+")")
                    Divider()
                    LabeledContent("Latest available",value:notice.latest.version+" ("+String(notice.latest.build)+")")
                }.garlicFont(.subheadline).padding(16)
                    .background(surface,in:RoundedRectangle(cornerRadius:14))
                Button(action:onViewUpdate){
                    Text("View Update").garlicFont(.headline)
                        .frame(maxWidth:.infinity,minHeight:44)
                        .foregroundStyle(buttonLabelColor)
                        .background(buttonColor,in:RoundedRectangle(cornerRadius:12))
                }.buttonStyle(.plain)
                Button("Later",action:onLater)
                    .garlicFont(.body).frame(minHeight:44).tint(accent)
            }.frame(maxWidth:480).padding(24)
                .frame(maxWidth:.infinity)
        }.background(background.ignoresSafeArea())
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium,.large])
        .presentationDragIndicator(.visible)
    }
}
