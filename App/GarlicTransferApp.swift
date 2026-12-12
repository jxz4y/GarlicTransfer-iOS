import SwiftUI
import UniformTypeIdentifiers
import Security
import Network
import UIKit
import CryptoKit
import GarlicCore

private enum Keychain {
    static func query(_ origin:URL)->[String:Any] {
        [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"GarlicTransfer.iOS",kSecAttrAccount as String:origin==OnlineNetworkSettings.defaultOrigin ? "worker" : "worker:"+origin.absoluteString]
    }
    static func load(origin:URL) -> Credentials? {
        var q = query(origin); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?; guard SecItemCopyMatching(q as CFDictionary,&result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Credentials.self,from:data)
    }
    static func save(_ value: Credentials,origin:URL) throws {
        let data = try JSONEncoder().encode(value)
        let query=query(origin)
        var q = query; q[kSecValueData as String] = data; q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary,nil)
        if status == errSecDuplicateItem { guard SecItemUpdate(query as CFDictionary,[kSecValueData as String:data] as CFDictionary) == errSecSuccess else { throw WorkerError.invalid("Cannot update Keychain") } }
        else if status != errSecSuccess { throw WorkerError.invalid("Cannot save worker credentials in Keychain") }
    }
}
struct Item: Codable, QueueSubmissionEntry {
    let id: UUID
    let filename: String
    let localPath: String
    let operation: GarlicCore.Operation
    let account: String
    var phase: String = "pending"
    var job: Job?
    // A 404 is not evidence of terminal failure. Preserve the accepted job.
    var remoteJobUnavailable:Bool?
    var output: String?
    var ownerID: String?
    var ownerChecked: Bool?
    var ownerError: String?
    var sourceResultID: UUID?
    var batchID: UUID?
    var targetTitleID: String?
    // The leader's local UUID identifies all members of one accepted remote job.
    var remoteBatchID: UUID?
    var remoteEncryptImage: SaveWorkspace.EncryptionBatchImage?
    // Explicit retry after a confirmed batch failure must not repeat the same archive.
    var retryEncryptIndividually: Bool?
    var completedAt: Date?
    var importSessionID: UUID?
    var importedAt: Date?
    // Local-only encrypted upload imports use the existing image result
    // storage format, but have never been submitted to a processing worker.
    var directUploadImport: Bool?
}
@MainActor final class Model: ObservableObject {
    @Published var credentials = Keychain.load(origin:OnlineNetworkSettings.savedOrigin)
    @Published private(set) var garlicSavesAccount:GarlicSavesAccount?
    @Published private(set) var accountStatusLoading=false
    @Published private(set) var accountStatusUnavailable=false
    @Published private(set) var accountStatusRejected=UserDefaults.standard.bool(forKey:"garlicRevocationCleanupPending")
    @Published private(set) var revocationCleanupPending=UserDefaults.standard.bool(forKey:"garlicRevocationCleanupPending")
    var garlicSavesAuthorizationState:GarlicSavesAuthorizationState {
        .resolve(hasCredentials:credentials != nil,checking:accountStatusLoading,verified:garlicSavesAccount != nil,rejected:accountStatusRejected,unavailable:accountStatusUnavailable)
    }
    var garlicSavesAuthorizationLabel:String {
        switch garlicSavesAuthorizationState {
        case .missing,.rejected:return "Not authorized"
        case .checking:return "Checking account…"
        case .verified:return credentials?.installation_id.isEmpty == true ? "Server key configured" : "Authorized"
        case .unavailable:return "Not verified"
        }
    }
    var garlicSavesHomeAuthorizationLabel:String {
        if !officialHostedQueue {return garlicSavesAuthorizationLabel}
        switch garlicSavesAuthorizationState {
        case .missing,.rejected:return "GarlicSaves not authorized"
        case .verified:return "GarlicSaves authorized"
        case .checking,.unavailable:return garlicSavesAuthorizationLabel
        }
    }
    var transferOracleStatusVerified:Bool {
        transferBackendReady && (useLocalTransferOracle || garlicSavesAuthorizationState == .verified)
    }
    var oracleSettingsStatusVerified:Bool {
        backendReady && transferOracleStatusVerified && (useLocalWorker || garlicSavesAuthorizationState == .verified)
    }
    private var accountStatusChecked:Date?
    var supporterAPICheckedAt:Date? {accountStatusChecked}
    private var accountRefreshTask:Task<Void,Never>?
    private var accountRefreshID=UUID()
    private func invalidateAccountStatus(preserveRejection:Bool=false) {
        accountRefreshID=UUID()
        accountRefreshTask?.cancel();accountRefreshTask=nil
        garlicSavesAccount=nil;accountStatusChecked=nil
        accountStatusLoading=false;accountStatusUnavailable=false
        if !preserveRejection {accountStatusRejected=false}
    }
    func refreshAccountStatus(force:Bool=false,duringAuthorization:Bool=false)async {
        guard !authorizationInProgress || duringAuthorization else{return}
        guard let credential=credentials else{invalidateAccountStatus();return}
        if let existing=accountRefreshTask {await existing.value;return}
        if !force,let checked=accountStatusChecked,Date().timeIntervalSince(checked)<60{return}
        let origin=workerOrigin,key=credential.worker_key,client=api,id=UUID()
        accountRefreshID=id;accountStatusLoading=true
        let task=Task { [weak self] in
            guard let self else{return}
            defer {
                if self.accountRefreshID==id {
                    self.accountStatusLoading=false;self.accountRefreshTask=nil
                }
            }
            do {
                let account=try await client.accountStatus(key:key)
                try Task.checkCancellation()
                guard self.accountRefreshID==id,self.workerOrigin==origin,self.credentials?.worker_key==key else{return}
                self.garlicSavesAccount=account
                self.accountStatusChecked=Date();self.accountStatusUnavailable=false;self.accountStatusRejected=false
                self.checkpointRevokedJobsIfIdle()
                if self.status==GarlicSavesAuthorizationState.reauthorizeMessage {self.status="Authorized"}
            } catch {
                guard !Task.isCancelled,self.accountRefreshID==id,self.workerOrigin==origin,self.credentials?.worker_key==key else{return}
                self.garlicSavesAccount=nil
                self.accountStatusChecked=Date();self.accountStatusUnavailable=true
                if GarlicSavesAuthorizationState.isRejection(error) {
                    self.handleConfirmedRevocation()
                } else if (error as? URLError)?.code == .timedOut {
                    self.recordLog("Authorization","Account verification timed out.")
                }
            }
        }
        accountRefreshTask=task
        await task.value
    }
    private var remoteWorkAllowed:Bool {
        !revocationCleanupPending && GarlicSavesAuthorizationState.allowsRemoteWork(hasCredentials:credentials != nil,rejected:accountStatusRejected)
    }
    private func requireRemoteAuthorization(key:String,refresh:Bool=false)async throws {
        if refresh {await refreshAccountStatus(force:true)}
        try Task.checkCancellation()
        guard credentials?.worker_key==key,remoteWorkAllowed else {
            throw WorkerError.invalid(GarlicSavesAuthorizationState.reauthorizeMessage)
        }
    }
    // A generic job-level 403 may mean the operation or job token was
    // denied, not that the account was revoked. Verify the account separately.
    private func noteRemoteAuthorizationFailure(_ error:Error)async {
        guard !Task.isCancelled,GarlicSavesAuthorizationState.needsAccountVerification(error) else{return}
        if GarlicSavesAuthorizationState.isInstallationMismatch(error) {
            invalidateAccountStatus(preserveRejection:true)
            accountStatusChecked=Date();handleConfirmedRevocation()
        } else {
            await refreshAccountStatus(force:true)
        }
    }
    private func handleConfirmedRevocation() {
        let first = !accountStatusRejected
        accountStatusRejected=true
        guard first || revocationCleanupPending else{return}
        if first {recordLog("Authorization","Account verification rejected.")}
        revocationCleanupPending=true
        UserDefaults.standard.set(true,forKey:"garlicRevocationCleanupPending")
        if runningOperation != nil && !useLocalWorker {task?.cancel()}
        checkpointRevokedJobsIfIdle()
    }
    // Revocation stops hosted requests, not ownership of queued work. Persist
    // the acceptance receipt before any credential replacement. Leave all
    // phases, job tokens, batch mappings, inputs and outputs untouched.
    @discardableResult private func checkpointRevokedJobsIfIdle()->Bool {
        guard revocationCleanupPending else{return true}
        guard !busy,queueAvailable else{return false}
        do {
            try flushAcceptedJobCheckpoint()
            // Keep the durable rejection across restarts until verification
            // succeeds or a different credential has been approved and saved.
            if !accountStatusRejected && garlicSavesAccount != nil {
                revocationCleanupPending=false
                UserDefaults.standard.removeObject(forKey:"garlicRevocationCleanupPending")
            }
            return true
        } catch {
            recordLog("Queue",GarlicSavesAuthorizationState.reauthorizeMessage)
            return false
        }
    }
    var savedRevokedInputs:[Item] {items.filter{$0.phase==QueueRecovery.savedInputPhase && $0.operation==operation}}
    func savedInputURL(_ item:Item)->URL {directory.appendingPathComponent(item.localPath)}
    func queueSavedInput(_ id:UUID) {
        guard !busy,queueAvailable,backendReady,!revocationCleanupPending,
              let index=items.firstIndex(where:{$0.id==id && $0.phase==QueueRecovery.savedInputPhase}) else{return}
        let item=items[index]
        guard let size=try? savedInputURL(item).resourceValues(forKeys:[.fileSizeKey]).fileSize,size>0,size<=saveInputLimit else {
            status="Input exceeds the selected worker size limit.";return
        }
        let previous=items
        items.remove(at:index)
        var queued=item;queued.phase="pending"
        appendToQueue(queued)
        do {try persist();status="Saved input queued. Tap Start / resume queue."}
        catch {items=previous;status="Queue removal failed: "+error.localizedDescription}
    }
    private func refreshAccountSoon(force:Bool=false) {
        Task { [weak self] in await self?.refreshAccountStatus(force:force) }
    }
    @Published private(set) var useLocalWorker=UserDefaults.standard.bool(forKey:"useLocalJBWorker")
    @Published private(set) var useLocalTransferOracle=TransferOraclePolicy.initialChoice(saved:UserDefaults.standard.object(forKey:"useLocalTransferOracle") as? Bool,legacyLocal:UserDefaults.standard.bool(forKey:"useLocalJBWorker"))
    @Published private(set) var experimentalFolderImport=false
    var folderImportEnabled:Bool {
        experimentalFolderImport && UpdateMonitor.shared.developerAccessGranted && usesOfficialLoadPolicy
    }
    func resetDeveloperExperiments(){experimentalFolderImport=false}
    func setExperimentalFolderImport(_ enabled:Bool) {
        guard !busy else{return}
        experimentalFolderImport=enabled && UpdateMonitor.shared.developerAccessGranted && usesOfficialLoadPolicy
    }
    @Published private(set) var workerOrigin=OnlineNetworkSettings.savedOrigin
    private var localSession:LocalJBSession?
    @Published private(set) var volunteerReceipt:VolunteerWorkerReceipt? = {
        guard let data=UserDefaults.standard.data(forKey:"volunteerWorkerReceipt") else{return nil}
        return try? JSONDecoder().decode(VolunteerWorkerReceipt.self,from:data)
    }()
    @Published private(set) var volunteerPortReachable:Bool?=nil
    @Published private(set) var volunteerStatus=UserDefaults.standard.data(forKey:"volunteerWorkerReceipt")==nil ? "Not started from this app." : "Previous worker launch recorded. Check your PS5 to confirm its status."
    @Published private(set) var volunteerLogs:[ReportLine]=[]
    @Published private(set) var volunteerLogStorageError=false
    private var volunteerLogFile:URL {directory.appendingPathComponent("volunteer-worker-logs.json")}
    private func persistVolunteerLogs() {
        do {
            try JSONEncoder().encode(volunteerLogs).write(to:volunteerLogFile,options:[.atomic,.completeFileProtection])
            volunteerLogStorageError=false
        } catch {volunteerLogStorageError=true}
    }
    func clearVolunteerLogs() {
        let previous=volunteerLogs
        volunteerLogs=[]
        persistVolunteerLogs()
        if volunteerLogStorageError {volunteerLogs=previous}
    }
    var volunteerLogReport:String {
        "GarlicTransfer iOS "+AppBuild.display+"\n"+volunteerLogs.map(\.text).joined(separator:"\n")
    }
    var volunteerMayBeRunning:Bool {volunteerReceipt != nil}
    private var volunteerTransferConflict:Bool {
        guard let receipt=volunteerReceipt,let console=selectedConsole else{return false}
        return receipt.conflicts(ip:console.ip,hostID:console.info.hostID)
    }
    var canStartVolunteer:Bool {
        canInspectLocalWorker && !uploadReviewActive && queueAvailable && !volunteerMayBeRunning &&
        !useLocalWorker && !useLocalTransferOracle && localConfig?.loaderPort==VolunteerWorkerRelease.loaderPort
    }
    // Existing config edits do not deploy, stop or reload the worker.
    var canConfigureVolunteerFTP:Bool {
        if canStartVolunteer {return true}
        guard canInspectLocalWorker,!uploadReviewActive,queueAvailable,
              !useLocalWorker,!useLocalTransferOracle,
              let receipt=volunteerReceipt,let config=localConfig,
              config.loaderPort==VolunteerWorkerRelease.loaderPort else{return false}
        return receipt.allowsEmergencyStop(ip:config.ip,hostID:config.hostID)
    }
    var canStopVolunteer:Bool {
        guard canInspectLocalWorker,let receipt=volunteerReceipt,let config=localConfig else{return false}
        return receipt.allowsEmergencyStop(ip:config.ip,hostID:config.hostID)
    }
    private func saveVolunteerReceipt(_ receipt:VolunteerWorkerReceipt?) {
        if let receipt,let encoded=try? JSONEncoder().encode(receipt) {
            UserDefaults.standard.set(encoded,forKey:"volunteerWorkerReceipt")
        }else{UserDefaults.standard.removeObject(forKey:"volunteerWorkerReceipt")}
        volunteerReceipt=receipt
        volunteerPortReachable=nil
    }
    @Published private(set) var volunteerFTPSettings:VolunteerWorkerConfig?
    @Published private(set) var volunteerFTPRevision=UUID()
    @Published private(set) var volunteerFTPStatus=""
    func configureVolunteerFTP(confirmed:LocalJBConfiguration,port:UInt16,settings:VolunteerWorkerConfig?,workerKey:String?=nil) {
        guard canConfigureVolunteerFTP,localConfig==confirmed,port>0,
              ![9021,9022,9023,9024,8088].contains(Int(port)),
              workerKey==nil || canStartVolunteer else{
            volunteerFTPStatus="FTP request blocked. Check the selected PS5 and worker state."
            recordLog("Volunteer worker warning",volunteerFTPStatus)
            return
        }
        guard VolunteerWorkerConfig.permitsFTPKey(workerKey,personalKey:credentials?.worker_key) else{
            volunteerFTPStatus="Generate a separate volunteer worker key on GarlicSaves."
            return
        }
        let existingSession=volunteerMayBeRunning
        volunteerFTPSettings=nil
        volunteerFTPStatus=settings==nil ? "Reading worker configuration…" : "Applying worker configuration…"
        launch(localHelperControl:true){[self] in
            do {
                recordLog("Volunteer worker",volunteerFTPStatus)
                if let settings {
                    recordLog("Volunteer worker","Requested config.ini settings: pollInterval=\(settings.pollInterval), httpConcurrentWorkers=\(settings.httpWorkers).")
                }
                let result=try await LocalJBSession(configuration:confirmed).volunteerFTP(port:port,settings:settings,workerKey:workerKey,allowRecordedVolunteer:existingSession)
                volunteerFTPSettings=result.settings
                switch result.outcome {
                case .read: volunteerFTPStatus="Worker configuration loaded."
                case .unchanged: volunteerFTPStatus="No changes needed. The PS5 already has these settings."
                case .created,.updated: volunteerFTPStatus=existingSession ? "Configuration saved and verified. Changes take effect on the next worker launch." : "Worker configuration verified on PS5."
                }
                volunteerFTPRevision=UUID()
                recordLog("Volunteer worker success",volunteerFTPStatus)
                recordLog("Volunteer worker success","Verified config.ini settings: pollInterval=\(result.settings.pollInterval), httpConcurrentWorkers=\(result.settings.httpWorkers).")
            }catch{
                volunteerFTPStatus=error.localizedDescription
                recordLog("Volunteer worker error",volunteerFTPStatus)
                throw error
            }
        }
    }
    func startVolunteer(confirmed:LocalJBConfiguration) {
        guard canStartVolunteer,localConfig==confirmed else{return}
        launch(localHelperControl:true) { [self] in
            let session=LocalJBSession(configuration:confirmed)
            do {
                volunteerStatus="Downloading and verifying official worker…"
                recordLog("Volunteer worker",volunteerStatus)
                let bytes=try await session.prepareVolunteerPayload(report:{[weak self] message in
                    await MainActor.run {self?.recordLog("Volunteer worker success",message)}
                })
                try Task.checkCancellation()
                guard localConfig==confirmed else{throw WorkerError.invalid("Selected JB PS5 changed.")}
                // Persist before delivery: interrupted transmission is ambiguous.
                var receipt=VolunteerWorkerReceipt(ip:confirmed.ip,hostID:confirmed.hostID)
                saveVolunteerReceipt(receipt)
                volunteerStatus="Sending official worker…"
                recordLog("Volunteer worker",volunteerStatus)
                try await session.deliverVolunteerPayload(bytes)
                receipt.delivered=true;saveVolunteerReceipt(receipt)
                volunteerStatus="Payload sent. Check your PS5 to confirm startup. Server registration is not verified."
                recordLog("Volunteer worker success","Payload transmission completed.")
                recordLog("Volunteer worker warning",volunteerStatus)
                // A delivered ELF is not evidence of server registration.
                // Probe briefly without sending another payload or a stop command.
                for attempt in 0..<3 {
                    if Task.isCancelled {break}
                    do {
                        try await Task.sleep(nanoseconds:1_000_000_000)
                        let reachable=try await session.volunteerKillPortReachable()
                        volunteerPortReachable=reachable
                        if reachable {
                            volunteerStatus="Emergency stop port reachable. Worker identity and server status are not verified."
                            recordLog("Volunteer worker success","Worker port reachable.")
                            break
                        }
                        if attempt==2 {recordLog("Volunteer worker warning","Payload sent. Check your PS5 to confirm startup. Server registration is not verified.")}
                    } catch {break}
                }
            }catch{
                volunteerStatus=error.localizedDescription
                recordLog("Volunteer worker error",volunteerStatus)
                if volunteerReceipt != nil {recordLog("Volunteer worker warning","Launch not confirmed. Check the PS5 before retrying.")}
                else {recordLog("Volunteer worker warning","Preflight blocked. No payload was sent.")}
                throw error
            }
        }
    }
    func checkVolunteer() {
        guard canInspectLocalWorker,let receipt=volunteerReceipt,let config=localConfig,
              receipt.ip==config.ip,receipt.hostID==config.hostID.lowercased() else{return}
        launch(localHelperControl:true){[self] in
            do {
                recordLog("Volunteer worker","Checking worker port…")
                let reachable=try await LocalJBSession(configuration:config).volunteerKillPortReachable()
                volunteerPortReachable=reachable
                volunteerStatus=reachable ? "Emergency stop port reachable. Worker identity and server status are not verified." : "Emergency stop port refused the connection. Check your PS5 to confirm the worker has stopped."
                if reachable {recordLog("Volunteer worker success","Worker port reachable.")}
                recordLog("Volunteer worker warning",volunteerStatus)
            }catch{volunteerPortReachable=nil;volunteerStatus=error.localizedDescription;recordLog("Volunteer worker error",volunteerStatus);throw error}
        }
    }
    func stopVolunteer(confirmed:VolunteerWorkerReceipt) {
        guard canStopVolunteer,volunteerReceipt==confirmed,let config=localConfig else{return}
        launch(localHelperControl:true){[self] in
            do {
                recordLog("Volunteer worker","Sending emergency stop…")
                // A failed or interrupted stop transmission can still have reached the PS5.
                var receipt=confirmed
                receipt.stopRequested=true
                saveVolunteerReceipt(receipt)
                let session=LocalJBSession(configuration:config)
                guard try await session.volunteerKillPortReachable() else {
                    volunteerPortReachable=false
                    volunteerStatus="Emergency stop port refused the connection. Check your PS5 to confirm the worker has stopped."
                    recordLog("Volunteer worker warning",volunteerStatus)
                    return
                }
                try await session.emergencyStopVolunteer()
                volunteerStatus="Emergency stop sent. Confirm shutdown on the PS5 before clearing the session."
                recordLog("Volunteer worker warning",volunteerStatus)
            }catch{volunteerStatus=error.localizedDescription;recordLog("Volunteer worker error",volunteerStatus);throw error}
        }
    }
    func confirmVolunteerStopped(confirmed:VolunteerWorkerReceipt) {
        guard canInspectLocalWorker,volunteerReceipt==confirmed,let config=localConfig,
              confirmed.ip==config.ip,confirmed.hostID==config.hostID.lowercased() else{return}
        launch(localHelperControl:true){[self] in
            do {
                let reachable=try await LocalJBSession(configuration:config).volunteerKillPortReachable()
                volunteerPortReachable=reachable
                guard !reachable,volunteerReceipt==confirmed else {
                    volunteerStatus="Worker port is still reachable. Session retained."
                    recordLog("Volunteer worker warning",volunteerStatus)
                    return
                }
                saveVolunteerReceipt(nil)
                volunteerStatus="Console shutdown confirmed by user."
                recordLog("Volunteer worker success",volunteerStatus)
            } catch {
                volunteerPortReachable=nil
                volunteerStatus="Shutdown could not be verified. Session retained."
                recordLog("Volunteer worker warning",volunteerStatus)
            }
        }
    }
    private var backendSwitchIdle:Bool {!busy && !searching && !pairing && queueAvailable}
    private func isRestartableLocalItem(_ item:Item)->Bool {
        item.phase=="local-interrupted" && item.job==nil && item.output==nil && item.remoteBatchID==nil && item.remoteEncryptImage==nil
    }
    var interruptedLocalSwitchCount:Int {
        useLocalWorker ? items.filter{isRestartableLocalItem($0)}.count : 0
    }
    private var hasBackendBoundJobs:Bool {
        items.contains{QueueRecovery.isActivePhase($0.phase) && ($0.job != nil || $0.phase != "pending")}
    }
    var canSwitchBackend:Bool {
        backendSwitchIdle && !items.contains{item in
            QueueRecovery.isActivePhase(item.phase) && (item.job != nil || item.phase != "pending") &&
            !(useLocalWorker && isRestartableLocalItem(item))
        }
    }
    var backendSwitchBlockReason:String? {
        if busy || pairing {return "Active work is running. Wait for it to finish or cancel it in Activity."}
        if searching {return "Console discovery is running. Try again when it finishes."}
        if !queueAvailable {return "The queue could not be opened. Check Diagnostics before switching."}
        if !canSwitchBackend {return "Resolve active or interrupted jobs before changing the Oracle backend."}
        return nil
    }
    // Inspecting or configuring an unused local backend must not require
    // clearing interrupted remote jobs. Keep the active local queue protected.
    var canInspectLocalWorker:Bool {!busy && !searching && !pairing}
    var canConfigureLocalWorker:Bool {!volunteerMayBeRunning && canInspectLocalWorker && (!useLocalWorker || (backendSwitchIdle && !hasBackendBoundJobs))}
    var canStartLocalHelper:Bool {!volunteerMayBeRunning && canInspectLocalWorker && queueAvailable && (!useLocalWorker || !items.contains{item in
        QueueRecovery.isActivePhase(item.phase) && (item.job != nil || item.phase != "pending") && !isRestartableLocalItem(item)
    })}
    var localWorkerConfigurationBlockReason:String? {
        if volunteerMayBeRunning {return "Confirm the volunteer worker has stopped before using or configuring the personal local helper."}
        if busy || pairing {return "Active work is running. Wait for it to finish or cancel it in Activity."}
        if searching {return "Console discovery is running. Try again when it finishes."}
        if useLocalWorker && !queueAvailable {return "The active local queue could not be opened. Diagnostics are available; configuration is protected."}
        if useLocalWorker && !canConfigureLocalWorker {return "The active local backend has unfinished jobs. Resolve those jobs before changing its configuration or starting/stopping the helper. Read-only diagnostics are still available."}
        return nil
    }
    var localConfig:LocalJBConfiguration? {LocalJBConfiguration.saved}
    var backendReady:Bool {useLocalWorker ? (localConfig != nil && !volunteerMayBeRunning) : remoteWorkAllowed}
    var transferBackendReady:Bool {!volunteerTransferConflict && TransferOraclePolicy.ready(local:useLocalTransferOracle,localConfigured:localConfig != nil && !volunteerMayBeRunning,remoteAuthorized:remoteWorkAllowed)}
    var transferOracleVolunteerBlocked:Bool {volunteerTransferConflict || (useLocalTransferOracle && volunteerMayBeRunning)}
    var canSwitchTransferOracle:Bool {!busy && !searching && !pairing && !uploadReviewActive}
    var transferOracleSwitchBlockReason:String? {
        guard !canSwitchTransferOracle else{return nil}
        if uploadReviewActive {return "Finish the current transfer review before changing the transfer Oracle."}
        return "Wait for active work or console discovery to finish."
    }
    private var transferKey:String? {useLocalTransferOracle ? (localConfig == nil ? nil : "") : (remoteWorkAllowed ? credentials?.worker_key : nil)}
    func selectTransferOracle(local:Bool)throws {
        guard local != useLocalTransferOracle else{return}
        guard canSwitchTransferOracle else{throw WorkerError.invalid("Finish active transfers before changing the transfer Oracle.")}
        if local && volunteerMayBeRunning {throw WorkerError.invalid("Confirm the volunteer worker has stopped before selecting local processing or Oracle.")}
        if local && localConfig==nil {throw WorkerError.invalid("Select an eligible JB PS5 first.")}
        useLocalTransferOracle=local
        UserDefaults.standard.set(local,forKey:"useLocalTransferOracle")
        recordLog("Transfer",local ? "Local transfer Oracle selected." : "GarlicSaves transfer Oracle selected.")
    }
    @Published private var recentTransferQueue:TransferOracleQueueSnapshot?
    private var recentTransferQueueAt=Date.distantPast
    private var freeQueueLastAttempt=Date.distantPast
    private var freeQueueRefreshTask:Task<Void,Never>?
    private var freeQueueMonitor:Task<Void,Never>?
    @Published private(set) var freeQueueRefreshing=false
    @Published private(set) var freeQueueRefreshFailed=false
    var officialHostedQueue:Bool {workerOrigin==OnlineNetworkSettings.defaultOrigin}
    var freeQueueCount:Int? {
        guard let snapshot=recentTransferQueue else{return nil}
        return FreeQueuePolicy.freshCount(snapshot.freeQueued,timestamp:snapshot.updatedAt,now:Date())
    }
    var lastFreeQueueCount:Int? {recentTransferQueue?.freeQueued}
    var freeQueueUpdatedAt:Date? {recentTransferQueue?.updatedAt}
    var freeQueueClosed:Bool? {
        guard let snapshot=recentTransferQueue else{return nil}
        return FreeQueuePolicy.freshClosure(snapshot.freeQueueClosed,timestamp:snapshot.updatedAt,now:Date())
    }
    var freeQueueCapacityBlocked:Bool {FreeQueuePolicy.capacityBlocked(freeCount:freeQueueCount,closed:freeQueueClosed)}
    var freeQueueFull:Bool {officialHostedQueue && !hasVerifiedPriority && freeQueueCapacityBlocked}
    var freeQueueBlockMessage:String {freeQueueClosed == true ? FreeQueuePolicy.closedMessage : FreeQueuePolicy.fullMessage}
    var showTransferFreeQueueNotice:Bool {officialHostedQueue && !useLocalTransferOracle && !hasVerifiedPriority}
    var transferFreeQueueBlocked:Bool {
        FreeQueuePolicy.blocksNewTransfer(official:officialHostedQueue,local:useLocalTransferOracle,freeCount:freeQueueCount,priority:hasVerifiedPriority,closed:freeQueueClosed)
    }
    private func rememberFreeQueue(_ snapshot:TransferOracleQueueSnapshot) {
        guard officialHostedQueue else{return}
        if let previous=recentTransferQueue, snapshot.timestamp<previous.timestamp {return}
        recentTransferQueue=snapshot;recentTransferQueueAt=Date()
        freeQueueRefreshFailed=false
    }
    func refreshFreeQueue(force:Bool=false)async {
        guard officialHostedQueue,!Task.isCancelled else{return}
        if let existing=freeQueueRefreshTask {await existing.value;return}
        let age=Date().timeIntervalSince(freeQueueLastAttempt)
        if !force,age>=0,age<8 {return}
        freeQueueLastAttempt=Date()
        freeQueueRefreshing=true
        let client=api,origin=workerOrigin,proxy=proxyAddress
        // Independent read-only refresh. Keep the three-second transfer
        // preflight deadline, but allow the display probe more time.
        let work=Task { [weak self] in
            guard let self else{return}
            defer{self.freeQueueRefreshing=false;self.freeQueueRefreshTask=nil}
            do {
                let snapshot=try await client.transferQueueSnapshot(timeout:10)
                try Task.checkCancellation()
                guard self.workerOrigin==origin,self.proxyAddress==proxy else{return}
                self.rememberFreeQueue(snapshot)
            } catch {
                guard !Task.isCancelled,self.workerOrigin==origin,self.proxyAddress==proxy else{return}
                self.freeQueueRefreshFailed=true
            }
        }
        freeQueueRefreshTask=work
        await work.value
    }
    private func monitorFreeQueue(_ active:Bool) {
        freeQueueMonitor?.cancel();freeQueueMonitor=nil
        guard active else{return}
        freeQueueMonitor=Task { [weak self] in
            while !Task.isCancelled {
                guard let self else{return}
                if self.officialHostedQueue && (!self.useLocalWorker || !self.useLocalTransferOracle) {
                    await self.refreshFreeQueue()
                }
                do {try await Task.sleep(for:.seconds(FreeQueuePolicy.refreshInterval(count:self.freeQueueCount,failed:self.freeQueueRefreshFailed)))} catch{return}
            }
        }
    }
    private func prepareTransferOracle(report:(String)->Void)async throws {
        guard useLocalTransferOracle else {
            guard let key=credentials?.worker_key else{throw WorkerError.invalid(GarlicSavesAuthorizationState.reauthorizeMessage)}
            // Reuse a recent account verification and avoid a redundant job-list GET.
            try await api.checkPairingSubmissionAvailable()
            guard workerOrigin==OnlineNetworkSettings.defaultOrigin else {
                try await requireRemoteAuthorization(key:key,refresh:true)
                return
            }
            report("Checking GarlicSaves queue before connecting to PS5…")
            async let authorization:Void = refreshAccountStatus()
            let now=Date()
            var snapshot:TransferOracleQueueSnapshot?
            if let cached=recentTransferQueue,now.timeIntervalSince(recentTransferQueueAt)>=0,
               now.timeIntervalSince(recentTransferQueueAt)<15,
               TransferOraclePreflight.decision(queued:cached.queued,workers:cached.workersOnline,timestamp:cached.updatedAt,now:now) != .unknown {
                snapshot=cached
            } else {
                do {
                    let fresh=try await api.transferQueueSnapshot(timeout:3)
                    rememberFreeQueue(fresh)
                    snapshot=fresh
                } catch {
                    try Task.checkCancellation()
                    if let cached=recentTransferQueue,
                       (FreeQueuePolicy.blocksNew(freeQueued:cached.freeQueued,timestamp:cached.updatedAt,now:Date(),priority:hasVerifiedPriority,closed:cached.freeQueueClosed) || TransferOraclePreflight.decision(queued:cached.queued,workers:cached.workersOnline,timestamp:cached.updatedAt,now:Date()) == .deferTransfer) {snapshot=cached}
                }
            }
            await authorization
            try await requireRemoteAuthorization(key:key)
            try Task.checkCancellation()
            if let snapshot {
                if FreeQueuePolicy.blocksNew(freeQueued:snapshot.freeQueued,timestamp:snapshot.updatedAt,now:Date(),priority:hasVerifiedPriority,closed:snapshot.freeQueueClosed) {
                    throw WorkerError.invalid(snapshot.freeQueueClosed == true ? FreeQueuePolicy.closedMessage : FreeQueuePolicy.fullMessage)
                }
                switch TransferOraclePreflight.decision(queued:snapshot.queued,workers:snapshot.workersOnline,timestamp:snapshot.updatedAt,now:Date(),priority:hasVerifiedPriority) {
                case .unknown:break
                case .ready:report("GarlicSaves queue checked: \(snapshot.queued) queued.")
                case .warn:report("GarlicSaves is busy: \(snapshot.queued) queued. PS5 session keys may arrive too late.")
                case .deferTransfer:
                    throw WorkerError.invalid("GarlicSaves is overloaded (\(snapshot.queued) queued, \(snapshot.workersOnline) workers online). No PS5 transfer started. Try again when the queue settles.")
                }
            }
            let hasFreshLoad=snapshot.map{TransferOraclePreflight.decision(queued:$0.queued,workers:$0.workersOnline,timestamp:$0.updatedAt,now:Date()) != .unknown} ?? false
            if !hasFreshLoad {report("Queue statistics unavailable. Checking Oracle availability…")}
            if garlicSavesAuthorizationState != .verified {
                guard hasFreshLoad else{throw WorkerError.invalid("GarlicSaves account and queue checks unavailable. Try again when the server responds.")}
                do {try await api.verifyTransferJobEndpoint(key:key,timeout:4)}
                catch {
                    try Task.checkCancellation()
                    if GarlicSavesAuthorizationState.isRejection(error) {throw error}
                    throw WorkerError.invalid("GarlicSaves job endpoint is unavailable. No PS5 transfer started. Try again when the server responds.")
                }
            } else if !hasFreshLoad {
                report("GarlicSaves account verified. Continuing without a queue estimate.")
            }
            try await api.checkPairingSubmissionAvailable()
            try Task.checkCancellation()
            return
        }
        let session=try sessionForLocal()
        do{try await session.prepare()}
        catch is CancellationError {throw CancellationError()}
        catch{throw WorkerError.invalid("Local transfer Oracle is not ready. Check the JB PS5 and helper before retrying: "+error.localizedDescription)}
    }
    func selectBackend(local:Bool,requeueInterruptedLocal:Bool=false)throws {
        guard local != useLocalWorker else{return}
        guard canSwitchBackend else{throw WorkerError.invalid(backendSwitchBlockReason ?? "Resolve active or interrupted jobs before changing the Oracle backend.")}
        if local && volunteerMayBeRunning {throw WorkerError.invalid("Confirm the volunteer worker has stopped before selecting local processing or Oracle.")}
        if local && localConfig==nil {throw WorkerError.invalid("Select an eligible JB PS5 first.")}
        let count=interruptedLocalSwitchCount
        if !local && count>0 {
            guard requeueInterruptedLocal else{throw WorkerError.invalid("Confirm restarting interrupted local saves before switching.")}
            let previous=items
            let ids=Set(items.filter{isRestartableLocalItem($0)}.map(\.id))
            // Local operations have no resumable server job. Restart only from
            // the retained input, never send a local checkpoint to the remote API.
            for index in items.indices where ids.contains(items[index].id) {
                items[index].phase="pending"
            }
            do {try persist()} catch {items=previous;throw error}
            for id in ids {queueMessages.removeValue(forKey:id)}
            recordLog("Queue","Requeued \(count) interrupted local save(s) for manual restart. Original files retained.")
        }
        useLocalWorker=local;UserDefaults.standard.set(local,forKey:"useLocalJBWorker")
        status=local ? "Local JB worker selected." : "Remote Oracle selected."
    }
    func localConfigurationChanged(){objectWillChange.send()}
    private func sessionForLocal()throws->LocalJBSession {
        guard !volunteerMayBeRunning else{throw WorkerError.invalid("Confirm the volunteer worker has stopped before using the personal local helper.")}
        guard let config=localConfig else{throw WorkerError.invalid("Select an eligible JB PS5 in Oracle settings.")}
        if let localSession,localSession.configuration==config{return localSession}
        let session=LocalJBSession(configuration:config);localSession=session;return session
    }
    private func transferAPI()throws->WorkerClient {
        guard !volunteerTransferConflict else{throw WorkerError.invalid("Stop the volunteer worker before transferring saves to or from that PS5.")}
        guard useLocalTransferOracle else{return api}
        let session=try sessionForLocal()
        return WorkerClient(origin:workerOrigin,localDeriver:{client,server,deadline in
            try await session.derive(client:client,server:server,deadline:deadline)
        })
    }
    func startLocalHelper() {
        guard canStartLocalHelper else{status=localWorkerConfigurationBlockReason ?? "Local helper control is unavailable.";return}
        launch(localHelperControl:true) { [self] in
            let started=Date()
            TesterDiagnosticsStore.shared.capture("Local helper startup",rows:[.init(title:"Helper startup",state:"Info",detail:"Checking selected console and local worker. Deployment is conditional.")],started:started)
            status="Checking local helper…"
            do {
                let session=try sessionForLocal()
                try await session.prepare()
                status="Compatible local helper is ready."
                TesterDiagnosticsStore.shared.capture("Local helper startup",rows:[.init(title:"Helper startup",state:"Pass",detail:"Compatible garlic-local-v1 greeting received. Rerun port checks for Oracle and shutdown availability.")],started:started)
            }catch{
                let detail=error is CancellationError ? "Startup cancelled." : PrivacyText.redact(error.localizedDescription)
                TesterDiagnosticsStore.shared.capture("Local helper startup",rows:[.init(title:"Helper startup",state:error is CancellationError ? "Not tested" : "Fail",detail:detail)],started:started)
                throw error
            }
        }
    }
    func stopLocalHelper() {
        guard canConfigureLocalWorker else{status=localWorkerConfigurationBlockReason ?? "Local helper control is unavailable.";return}
        launch(localHelperControl:true) { [self] in
            let session=try sessionForLocal()
            try await session.stop(explicit:true)
            status="Local helper shutdown requested."
        }
    }
    private func finishLocalWork()async {
        guard let session=localSession,UserDefaults.standard.bool(forKey:"localJBStopAfterWork") else{return}
        do {try await session.stop(explicit:false)}
        catch {recordLog("Local worker","Automatic shutdown: "+error.localizedDescription)}
    }
    @Published private(set) var proxyAddress=OnlineNetworkSettings.savedProxy?.address ?? ""
    @Published private(set) var uiLanguage=UserDefaults.standard.string(forKey:"uiLanguage") ?? "auto"
    var workerDashboard:URL {workerOrigin.appendingPathComponent("dashboard")}
    private var hostedServerChangeIdle:Bool {
        !busy && !searching && !pairing && !uploadReviewActive && !authorizationInProgress &&
        queueAvailable && !revocationCleanupPending
    }
    var hostedServerBlockingItems:[Item] {
        items.filter { item in
            QueueRecovery.blocksHostedServerChange(phase:item.phase,
                hasRemoteBinding:item.job != nil || item.remoteBatchID != nil || item.remoteEncryptImage != nil || item.remoteJobUnavailable == true,
                hasOutput:item.output != nil)
        }
    }
    var canChangeWorkerOrigin:Bool {hostedServerChangeIdle && hostedServerBlockingItems.isEmpty}
    var hostedServerChangeBlockReason:String? {
        if busy || searching || pairing {return "Wait for active work or console discovery to finish."}
        if uploadReviewActive {return "Finish the current transfer review before changing servers."}
        if authorizationInProgress {return "Finish or cancel authorization before changing servers."}
        if !queueAvailable {return "The queue could not be opened. Check Diagnostics before switching."}
        if revocationCleanupPending {return GarlicSavesAuthorizationState.reauthorizeMessage}
        let blockers=hostedServerBlockingItems
        if blockers.isEmpty {return nil}
        if canRequeueHostedServerFailures {return "Confirmed failed jobs can be requeued without submitting them."}
        return "Resolve the unfinished jobs listed below on the current server before switching."
    }
    var canRequeueHostedServerFailures:Bool {
        guard hostedServerChangeIdle else{return false}
        let blockers=hostedServerBlockingItems
        return !blockers.isEmpty && blockers.allSatisfy { item in
            QueueRecovery.canResetConfirmedHostedFailure(phase:item.phase,hasJob:item.job != nil,hasOutput:item.output != nil,unavailable:item.remoteJobUnavailable == true) &&
            remoteBatchMembers(item).allSatisfy { member in
                QueueRecovery.canResetConfirmedHostedFailure(phase:member.phase,hasJob:member.job != nil,hasOutput:member.output != nil,unavailable:member.remoteJobUnavailable == true)
            }
        }
    }
    func requeueHostedServerFailures()throws {
        guard canRequeueHostedServerFailures else{throw WorkerError.invalid("Resolve the unfinished jobs listed below on the current server before switching.")}
        // Retire a stale acceptance receipt before resetting any confirmed job.
        try flushAcceptedJobCheckpoint()
        let blockers=hostedServerBlockingItems
        let ids=Set(blockers.map(\.id))
        var next=items
        for index in next.indices where ids.contains(next[index].id) {
            if next[index].operation == .encrypt && next[index].remoteBatchID != nil {
                next[index].retryEncryptIndividually=true
            }
            next[index].phase="pending";next[index].job=nil;next[index].remoteJobUnavailable=nil
            next[index].remoteBatchID=nil;next[index].remoteEncryptImage=nil
        }
        // Join the latest visible batch without changing completed items.
        // A legacy nil batch ID intentionally uses currentBatch's fallback.
        for op in Set(blockers.map(\.operation)) {
            let batch=next.last(where:{$0.operation==op && $0.phase != QueueRecovery.savedInputPhase && $0.directUploadImport != true})?.batchID
            for index in next.indices where next[index].operation==op && next[index].phase=="pending" {
                next[index].batchID=batch
            }
        }
        try persist(next)
        items=next
        for id in ids {queueMessages.removeValue(forKey:id)}
        status="Failed saves requeued. Tap Start / resume queue."
        recordLog("Queue","Requeued \(ids.count) saves after confirmed worker failure. Original files retained.")
    }
    func setUILanguage(_ value:String) {
        guard AppLocalization.languages.contains(value) else{return}
        uiLanguage=value;UserDefaults.standard.set(value,forKey:"uiLanguage")
    }
    func localized(_ message:String)->String { AppLocalization.message(message,language:uiLanguage) }
    var uiLocale:Locale {
        uiLanguage=="auto" ? .autoupdatingCurrent : Locale(identifier:uiLanguage)
    }
    func setWorkerOrigin(_ raw:String)throws {
        guard canChangeWorkerOrigin else{throw WorkerError.invalid(hostedServerChangeBlockReason ?? "Finish or resolve queued jobs before changing the server.")}
        let origin=try OnlineNetworkSettings.origin(raw)
        guard origin != workerOrigin else{return}
        try flushAcceptedJobCheckpoint()
        workerOrigin=origin
        recentTransferQueue=nil;recentTransferQueueAt = .distantPast;freeQueueLastAttempt = .distantPast;freeQueueRefreshFailed=false
        UserDefaults.standard.set(origin.absoluteString,forKey:OnlineNetworkSettings.originKey)
        invalidateAccountStatus()
        credentials=Keychain.load(origin:origin);authorization=nil
        api=WorkerClient(origin:origin,proxy:OnlineNetworkSettings.savedProxy,credentials:credentials)
        refreshAccountSoon(force:true)
        status=credentials==nil ? "Authorize this installation on the selected server." : "Server changed."
    }
    func setManualWorkerKey(_ raw:String)throws {
        guard canChangeWorkerOrigin else{throw WorkerError.invalid("Finish or resolve queued jobs before changing the server key.")}
        let key=raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !key.isEmpty,key.utf8.count<=4096,key.utf8.allSatisfy({$0>=33 && $0<=126}) else{throw WorkerError.invalid("Enter a valid nonempty server key.")}
        if credentials?.worker_key==key{return}
        let value=Credentials(worker_key:key,installation_id:"",username:nil)
        try Keychain.save(value,origin:workerOrigin)
        invalidateAccountStatus()
        credentials=value;authorization=nil
        api=WorkerClient(origin:workerOrigin,proxy:OnlineNetworkSettings.savedProxy,credentials:value)
        refreshAccountSoon(force:true)
        status="Manual server key saved. Not yet verified by the server."
    }
    func setOnlineProxy(_ raw:String)throws {
        guard !busy else{throw WorkerError.invalid("Pause active work before changing the proxy.")}
        let proxy=try OnlineNetworkSettings.proxy(raw)
        proxyAddress=proxy?.address ?? ""
        UserDefaults.standard.set(proxyAddress,forKey:OnlineNetworkSettings.proxyKey)
        api=WorkerClient(origin:workerOrigin,proxy:proxy,credentials:credentials)
        invalidateAccountStatus(preserveRejection:true);refreshAccountSoon(force:true)
    }
    @Published var authorization: DeviceCode?
    @Published private(set) var authorizationInProgress=false
    @Published private(set) var authorizationFeedback:String?
    @Published var operation: GarlicCore.Operation = .decrypt
    @Published var account = ""
    @Published private(set) var psnAccounts = PSNAccounts()
    @Published private(set) var accountsError: String?
    private var accountsAvailable = true
    @Published var consoleIP = ""
    @Published var console = "Not discovered"
    @Published var located: [LocatedConsole] = []
    @Published var selectedConsole: LocatedConsole?
    // A forgotten console may still be discovered; do not select it again
    // until the user deliberately chooses it.
    private var forgottenConsoleHosts=Set(UserDefaults.standard.stringArray(forKey:"forgottenPS5Hosts") ?? [])
    var canManageConsoles:Bool {!busy && !searching && !pairing && !uploadReviewActive}
    var discoveredConsoles:[LocatedConsole] {
        var byHost:[String:LocatedConsole]=[:]
        for result in located {byHost[result.info.hostID.lowercased()]=result}
        if let selectedConsole {byHost[selectedConsole.info.hostID.lowercased()]=selectedConsole}
        return byHost.values.sorted {
            let left=$0.info.name.localizedStandardCompare($1.info.name)
            return left == .orderedSame ? $0.info.hostID<$1.info.hostID : left == .orderedAscending
        }
    }
    func isSelectedConsole(_ result:LocatedConsole)->Bool {
        selectedConsole?.info.hostID.lowercased()==result.info.hostID.lowercased()
    }
    @Published var searching = false
    @Published var pairing = false
    @Published private(set) var downloading = false
    @Published private(set) var downloadStatus = "Ready to browse your paired PS5." { didSet { recordLog("Transfer",downloadStatus) } }
    @Published private(set) var downloadEntries:[ConsoleSaveEntry] = []
    @Published private(set) var downloadProfiles:[ConsoleDownloadProfile] = []
    @Published private(set) var downloadedFiles:[DownloadedFile] = []
    @Published private(set) var downloadPhase = "idle"
    @Published var transferHardware:UInt32 = 3
    private var chosenEntries:[UInt32]?
    private var finishDownload:Bool?
    private var downloadsRoot:URL {directory.appendingPathComponent("Downloads",isDirectory:true)}
    var canDownload:Bool {
        guard let console=selectedConsole else {return false}
        return !busy && !searching && transferBackendReady && ConsoleApprovalStore.exists(console.info.hostID)
    }
    func chooseDownloads(_ ids:[UInt32]) {
        guard downloading,downloadPhase=="select",!ids.isEmpty else {return}
        chosenEntries=ids
        downloadPhase="receiving"
    }
    func endDownload(reboot:Bool) {
        guard downloading,finishDownload==nil,downloadPhase=="finish" || downloadPhase=="select" else {return}
        finishDownload=reboot
        chosenEntries=[]
        downloadPhase="closing"
        downloadStatus=reboot ? "Ending Data Transfer mode, PS5 will reboot." : "Closing download session."
    }
    // Store only title IDs, not save names, owners or account information.
    // The console-specific cache lives alongside the existing metadata and
    // is removed by Reset PS5 Metadata.
    private func rememberDestinationTitles(_ entries:[ConsoleSaveEntry],profiles:[ConsoleDownloadProfile],host:String) {
        // Never infer a target account from a display name. Cache only exact account/title pairs.
        let accounts=Dictionary(profiles.compactMap{ profile -> (String,String)? in
            guard let account=profile.accountID,AccountID.valid(account) else{return nil}
            return (profile.id.lowercased(),account.lowercased())
        },uniquingKeysWith:{first,_ in first})
        let pairs=entries.compactMap{ entry -> UploadDestination? in
            guard let account=accounts[entry.owner.lowercased()],SaveOwner.validTitle(entry.titleID) else{return nil}
            return UploadDestination(title:entry.titleID,account:account)
        }
        if let folder=try? ConsoleUploadContext.folder(root:downloadsRoot,host:host) {
            let file=folder.appendingPathComponent("destination-accounts.json")
            // A failed refresh must not leave an old account-aware snapshot in use.
            try? FileManager.default.removeItem(at:file)
            do {
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.complete])
                try JSONEncoder().encode(Array(Set(pairs))).write(to:file,options:[.atomic,.completeFileProtection])
            } catch {recordLog("Transfer","Could not cache destination account and title pairs.")}
        }
        do {
            let folder=try ConsoleUploadContext.folder(root:downloadsRoot,host:host)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.complete])
            let titles=DestinationTitles.normalized(entries.map(\.titleID))
            try JSONEncoder().encode(titles).write(to:folder.appendingPathComponent("destination-titles.json"),options:[.atomic,.completeFileProtection])
        } catch {recordLog("Transfer","Could not cache destination game titles.")}
    }
    var destinationConsoleTitles:[String] {
        guard let host=selectedConsole?.info.hostID ?? preferredHost,
              let folder=try? ConsoleUploadContext.folder(root:downloadsRoot,host:host) else{return []}
        let file=folder.appendingPathComponent("destination-titles.json")
        guard let size=try? file.resourceValues(forKeys:[.fileSizeKey]).fileSize,size>0,size<=2*1024*1024,
              let bytes=try? Data(contentsOf:file),
              let ids=try? JSONDecoder().decode([String].self,from:bytes) else{return []}
        return DestinationTitles.normalized(ids)
    }
    var destinationDownloadedTitles:[String] {
        DestinationTitles.normalized(downloadedFiles.map(\.title))
    }
    private func waitForSelection(_ entries:[ConsoleSaveEntry],profiles:[ConsoleDownloadProfile],host:String) async throws -> [UInt32] {
        rememberDestinationTitles(entries,profiles:profiles,host:host)
        if finishDownload != nil {return []}
        downloadEntries=entries;downloadProfiles=profiles;chosenEntries=nil
        downloadPhase=entries.isEmpty ? "finish" : "select"
        let deadline=Date().addingTimeInterval(240)
        while Date()<deadline {
            try Task.checkCancellation()
            if let selected=chosenEntries {return selected}
            try await Task.sleep(for:.milliseconds(200))
        }
        throw WorkerError.invalid("Selection timed out. If the PS5 is still in Data Transfer mode, restart it from the console before reconnecting.")
    }
    private func waitForFinish() async throws -> Bool {
        if let finishDownload {return finishDownload}
        downloadPhase="finish"
        let deadline=Date().addingTimeInterval(120)
        while Date()<deadline {
            try Task.checkCancellation()
            if let finishDownload {return finishDownload}
            try await Task.sleep(for:.milliseconds(200))
        }
        return false
    }
    func startDownload() {
        if transferFreeQueueBlocked {downloadStatus=freeQueueBlockMessage;return}
        guard canDownload,let selected=selectedConsole,let approval=ConsoleApprovalStore.load(selected.info.hostID),let key=transferKey else {return}
        launch(usesLocalHelper:useLocalTransferOracle) { [self] in
            downloading=true;downloadPhase="connecting";downloadEntries=[];downloadProfiles=[];chosenEntries=nil;finishDownload=nil
            defer{downloading=false;downloadPhase="idle";downloadEntries=[];downloadProfiles=[]}
            do {
                try FileManager.default.createDirectory(at:downloadsRoot,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
                try await prepareTransferOracle {message in
                    downloadStatus=message;workLease.subtitle(message)
                }
                let hw=transferHardware
                try await NativeDownload.run(console:selected,approval:approval,hardware:hw,root:downloadsRoot,api:try transferAPI(),key:key,report:{[weak self] message in
                    await MainActor.run {self?.downloadStatus=message;self?.workLease.subtitle(message)}
                },choose:{[weak self] entries,profiles in
                    guard let self else {throw CancellationError()}
                    return try await self.waitForSelection(entries,profiles:profiles,host:selected.info.hostID)
                },onDownloaded:{[weak self] files in
                    await self?.receivedDownloads(files)
                },finish:{[weak self] in
                    guard let self else {throw CancellationError()}
                    return try await self.waitForFinish()
                })
                downloadStatus=finishDownload==true ? "End-session request sent. Wait for the PS5 home screen before reconnecting. Downloaded originals are in Saves." : "Session closed without reboot. If the console is still in Data Transfer mode, restart it before reconnecting. Downloaded originals are in Saves."
                status=downloadStatus
            } catch {
                if !useLocalTransferOracle {await noteRemoteAuthorizationFailure(error)}
                downloadStatus=error is CancellationError ? "Download stopped. Completed originals are preserved. If the PS5 remains in Data Transfer mode, restart it before reconnecting." : error.localizedDescription
                throw error
            }
        }
    }
    @Published private(set) var lastUploadSelection:Set<UUID>=[]
    @Published private(set) var uploading=false
    @Published private(set) var uploadNeedsPower=false
    @Published private(set) var uploadStatus="Ready to start a prepared transfer."
    @Published private(set) var uploadLogs:[ReportLine]=[]
    @Published private(set) var uploadHistory:[ReportLine]=[]
    private var uploadLogFile:URL {
        FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("GarlicTransfer",isDirectory:true)
            .appendingPathComponent("upload-log.json")
    }
    private func persistUploadHistory() {
        do {
            try FileManager.default.createDirectory(at:uploadLogFile.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.complete])
            try JSONEncoder().encode(uploadHistory).write(to:uploadLogFile,options:[.atomic,.completeFileProtection])
        } catch {
            // Cache may be purged or inaccessible while locked. Live logs remain usable.
        }
    }
    private func resetUploadDisplay() {
        uploadLogs=[]
        uploadStatus="Ready to start a prepared transfer."
    }
    var uploadHistoryReport:String {
        "GarlicTransfer iOS \(AppBuild.display) | \(UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS") \(UIDevice.current.systemVersion)\n"+uploadHistory.map(\.text).joined(separator:"\n")
    }
    var uploadReport:String {
        let version=AppBuild.display
        return "GarlicTransfers IOS \(version) | \(UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS") \(UIDevice.current.systemVersion)\n"+uploadLogs.map(\.text).joined(separator:"\n")
    }
    func noteUploadConsoleError(_ value:String) {
        let code=String(value.trimmingCharacters(in:.whitespacesAndNewlines).prefix(100))
        if !code.isEmpty {recordLog("Upload","User-reported PS5 error: "+code)}
    }
    private var uploadPowerConfirmed=false
    @Published private var uploadReviewActive=false
    func setUploadReviewActive(_ active:Bool) {
        if active && !uploadReviewActive && !uploading {resetUploadDisplay()}
        uploadReviewActive=active
        if !active {nextProbe=Date().addingTimeInterval(2)}
    }
    var uploadConsolePaired:Bool {
        guard let console=selectedConsole else{return false}
        return ConsoleApprovalStore.exists(console.info.hostID)
    }
    var uploadMetadataAvailable:Bool {
        guard UIApplication.shared.isProtectedDataAvailable,let host=selectedConsole?.info.hostID else{return false}
        return ConsoleUploadContext.isAvailable(root:downloadsRoot,host:host)
    }
    func didReturnFromMetadataBrowse() {
        guard uploadMetadataAvailable else{return}
        if uploadStatus.hasPrefix("No saved catalogue for the selected PS5") || uploadStatus.hasPrefix("Refresh PS5 metadata first") {
            uploadStatus="Ready to start a prepared transfer."
        }
    }
    func uploadBlockers(_ ids:Set<UUID>)->[String] {
        var reasons:[String]=[]
        if ids.isEmpty {reasons.append("Select at least one save.")}
        let originals=downloadedFiles.filter{ids.contains($0.id)}
        if !originals.isEmpty {
            if originals.count != ids.count {reasons.append("Transfer original and processed saves separately.")}
            if originals.contains(where:{!UploadWire.supportsImageSize($0.size)}) {
                reasons.append("Original save image must be nonempty and within the 80 MiB upload limit.")
            }
            if Set(originals.map{downloadedURL($0).deletingLastPathComponent()}).count>1 {reasons.append("Select saves from the same original download session")}
            if let host=selectedConsole?.info.hostID.lowercased(),originals.contains(where:{$0.sourceHostID.map{$0.lowercased() != host} ?? false}) {
                reasons.append("Original saves must be restored to their source PS5.")
            }
        }

        if searching {reasons.append("PS5 discovery is running.")}
        if selectedConsole==nil {reasons.append("Locate and select your PS5.")}
        else if !uploadConsolePaired {reasons.append("Pair the selected PS5 first.")}
        else if !uploadMetadataAvailable {reasons.append("Refresh PS5 metadata before transferring.")}
        if volunteerTransferConflict {reasons.append("Stop the volunteer worker before transferring saves to or from that PS5.")}
        else if !transferBackendReady {reasons.append(useLocalTransferOracle ? "Select a JB PS5 in Oracle settings." : "Authorize GarlicSaves in Settings.")}
        if busy {reasons.append("Another operation is running.")}
        return reasons
    }
    func canStartUpload(_ ids:Set<UUID>)->Bool {uploadBlockers(ids).isEmpty}
    func confirmUploadPower() {
        guard uploading,uploadNeedsPower,!uploadPowerConfirmed else{return}
        uploadPowerConfirmed=true;uploadNeedsPower=false
        recordLog("Upload","[Command] Manual source power confirmation.")
    }
    private func waitUploadPower() async throws {
        uploadNeedsPower=true;uploadPowerConfirmed=false
        defer{uploadNeedsPower=false}
        // Monotonic timer; manual Continue releases the same one-shot gate.
        // No detached timer or duplicate confirmation can outlive this request.
        let clock=ContinuousClock()
        let end=clock.now.advanced(by:.seconds(1))
        while clock.now<end {
            try Task.checkCancellation()
            if uploadPowerConfirmed{return}
            try await clock.sleep(until:min(end,clock.now.advanced(by:.milliseconds(50))))
        }
        try Task.checkCancellation()
        if !uploadPowerConfirmed {
            uploadPowerConfirmed=true
            recordLog("Upload","[Command] Automatic source power confirmation after 1 second.")
        }
    }
    /// Inspect retained encryption inputs first. A re-region input already
    /// contains the destination SFO. Encrypted-only imports have no readable
    /// SFO here; original download ancestry is the only safe local fallback.
    func detectedUploadTitles(_ ids:Set<UUID>) async ->[UUID:String] {
        let jobs=Dictionary(items.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        let originals=Dictionary(downloadedFiles.map{($0.id,$0.title)},uniquingKeysWith:{first,_ in first})
        let dir=directory
        let sources=ids.compactMap { id -> (UUID,[URL],String?)? in
            if let original=originals[id] {return (id,[],original)}
            guard let item=jobs[id],item.phase=="done",item.operation != .decrypt else{return nil}
            var cursor:UUID?=id,seen=Set<UUID>(),archives:[URL]=[]
            while let current=cursor,seen.insert(current).inserted,let job=jobs[current] {
                if job.operation == .encrypt {
                    archives.append(dir.appendingPathComponent(job.localPath))
                    break
                }
                if job.operation == .decrypt {
                    if let output=job.output {archives.append(dir.appendingPathComponent(output))}
                    break
                }
                cursor=job.sourceResultID
            }
            let fallback=SaveGameGrouping.resolve(id,target:{jobs[$0]?.targetTitleID},parent:{jobs[$0]?.sourceResultID},original:{originals[$0]})
            return (id,archives,fallback)
        }
        let work=Task.detached(priority:.utility){() -> [UUID:String] in
            var titles:[UUID:String]=[:]
            for (id,archives,fallback) in sources {
                if Task.isCancelled {break}
                let found=archives.lazy.compactMap{try? SaveOwner.archiveTitle(at:$0)}.first
                if let title=found ?? fallback,SaveOwner.validTitle(title){titles[id]=title}
            }
            return titles
        }
        return await withTaskCancellationHandler(operation:{await work.value},onCancel:{work.cancel()})
    }
    func existingUploadTitles(_ ids:Set<UUID>,destinationTitle:String)->[String] {
        // Older downloads may not record the account. Always show the
        // existing-save warning for a raw restore, even with a stale cache.
        let raw=downloadedFiles.filter{ids.contains($0.id)}
        if !raw.isEmpty {return Array(Set(raw.map(\.title))).sorted()}
        guard let host=selectedConsole?.info.hostID,
              let folder=try? ConsoleUploadContext.folder(root:downloadsRoot,host:host) else{return []}
        let file=folder.appendingPathComponent("destination-accounts.json")
        guard let size=try? file.resourceValues(forKeys:[.fileSizeKey]).fileSize,size>0,size<=4*1024*1024,
              let data=try? Data(contentsOf:file),let cached=try? JSONDecoder().decode([UploadDestination].self,from:data) else{return []}
        let known=Set(cached)
        let explicit=destinationTitle.trimmingCharacters(in:.whitespacesAndNewlines).uppercased()
        let originals=Dictionary(downloadedFiles.map{($0.id,$0.title)},uniquingKeysWith:{first,_ in first})
        let jobs=Dictionary(items.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        return Array(Set(items.filter{ids.contains($0.id)}.compactMap{item -> String? in
            let title=explicit.isEmpty ? SaveGameGrouping.resolve(item.id,target:{jobs[$0]?.targetTitleID},parent:{jobs[$0]?.sourceResultID},original:{originals[$0]}) : explicit
            guard let title,known.contains(UploadDestination(title:title,account:item.account.lowercased())) else{return nil}
            return title
        })).sorted()
    }
    func startUpload(_ ids:Set<UUID>,destinationTitle:String="",allowTitleOverride:Bool=false,confirmOriginalAccount:Bool=false) {
        if transferFreeQueueBlocked {uploadStatus=freeQueueBlockMessage;return}
        guard canStartUpload(ids),let console=selectedConsole,let approval=ConsoleApprovalStore.load(console.info.hostID),let key=transferKey else{return}
        lastUploadSelection=ids
        resetUploadDisplay()
        launch(usesLocalHelper:useLocalTransferOracle) { [self] in
            uploading=true;uploadStatus="Preparing and validating selected saves…"
            recordLog("Upload","--- New upload attempt: \(ids.count) selected results ---")
            defer{uploading=false;uploadNeedsPower=false;uploadPowerConfirmed=false}
            var transferStarted=false
            do {
                let package=try await prepareUploadLibrary(ids,destinationTitle:destinationTitle,allowTitleOverride:allowTitleOverride,confirmOriginalAccount:confirmOriginalAccount)
                defer{try? FileManager.default.removeItem(at:package.root)}
                try Task.checkCancellation()
                recordLog("Upload","Prepared \(package.count) images, \(package.bytes) bytes, catalogue integrity check passed.")
                recordLog("Upload",useLocalTransferOracle ? "Transfer Oracle: Local JB Worker" : (officialHostedQueue ? "Transfer Oracle: GarlicSaves" : "Transfer Oracle: Custom server"))
                try await prepareTransferOracle {message in
                    uploadStatus=message;recordLog("Upload",message);workLease.subtitle(message)
                }
                transferStarted=true
                try await NativeUpload.run(package:package,console:console,approval:approval,api:try transferAPI(),key:key,report:{[weak self] message in
                    await MainActor.run {self?.uploadStatus=message;self?.recordLog("Upload",message);self?.workLease.subtitle(message)}
                },waitPower:{[weak self] in
                    guard let self else{throw CancellationError()}
                    try await self.waitUploadPower()
                })
                status=uploadStatus
            } catch {
                if !useLocalTransferOracle {await noteRemoteAuthorizationFailure(error)}
                uploadStatus=error is CancellationError ? "Upload stopped. Console may contain partial changes. Check PS5 before trying again." : error.localizedDescription
                recordLog("Upload",uploadStatus)
                if !transferStarted && !(error is CancellationError) && !Task.isCancelled {
                    recordLog("Upload","Upload stopped during preparation; no transfer session was started. Completed saves are kept.")
                }
                if transferStarted && !(error is CancellationError) && !Task.isCancelled {
                    // NativeUpload has closed its listeners before reaching here.
                    // Check once immediately, then at 20-second intervals while absent.
                    for attempt in 0..<6 {
                        if attempt>0 {
                            do {try await Task.sleep(for:.seconds(20))} catch {break}
                        }
                        if Task.isCancelled {break}
                        let responds=(try? await LANDiscovery.scanAsync(manualIP:console.ip,cachedIP:nil,responseWindow:2))?.contains(where:{$0.info.hostID.lowercased()==console.info.hostID.lowercased()}) == true
                        if Task.isCancelled {break}
                        recordLog("Upload",responds ? "PS5 is responding on the network. Check the console before retrying." : "PS5 did not answer the presence check. It may be restarting or unavailable.")
                        if responds {break}
                    }
                }
                throw error
            }
        }
    }
    private func prepareUploadLibrary(_ ids:Set<UUID>,destinationTitle:String,allowTitleOverride:Bool,confirmOriginalAccount:Bool) async throws ->PreparedUpload {
        let selected=items.filter{ids.contains($0.id)}
        let raw=downloadedFiles.filter{ids.contains($0.id)}
        guard !ids.isEmpty,raw.count+selected.count==ids.count,selected.allSatisfy({$0.phase=="done" && $0.operation != .decrypt}) else{throw WorkerError.invalid("Select completed encrypted results")}
        guard raw.isEmpty || selected.isEmpty else{throw WorkerError.invalid("Transfer original and processed saves separately.")}
        guard let console=selectedConsole else{throw WorkerError.invalid("Locate the paired PS5 first")}
        recordLog("Upload","Checking saved metadata for the selected transfer PS5…")
        let context=try ConsoleUploadContext.load(root:downloadsRoot,host:console.info.hostID,deviceName:DeviceCopy.name)
        recordLog("Upload","Saved PS5 catalogue loaded.")
        let explicit=destinationTitle.trimmingCharacters(in:.whitespacesAndNewlines).uppercased()
        let detected=await detectedUploadTitles(ids)
        try Task.checkCancellation()
        let known=Set(detected.values)
        guard known.count<=1 else{throw WorkerError.invalid("Select saves for one game at a time.")}
        let automatic=detected.count==ids.count ? known.first : nil
        let title=explicit.isEmpty ? (automatic ?? "") : explicit
        guard SaveOwner.validTitle(title) else{throw WorkerError.invalid("Enter the destination PS5 title ID (PPSA followed by five digits) for imported or re-signed saves.")}
        guard !known.contains(where:{$0 != title}) || allowTitleOverride else{throw WorkerError.invalid("Confirm the manual destination title before transferring.")}
        if known.contains(where:{$0 != title}) {recordLog("Upload","Manual destination title override: "+title)}
        let root=directory.appendingPathComponent("UploadStaging",isDirectory:true)
        if !raw.isEmpty {
            guard confirmOriginalAccount,let first=raw.first,raw.allSatisfy({$0.title==title && $0.owner.lowercased()==first.owner.lowercased() && ($0.sourceHostID?.lowercased()==console.info.hostID.lowercased() || $0.sourceHostID==nil)}) else {
                throw WorkerError.invalid("Confirm the original PS5 account and title before restoring.")
            }
            let accounts=Set(raw.compactMap{$0.sourceAccountID?.lowercased()})
            guard accounts.count<=1 else{throw WorkerError.invalid("Original save account does not match the destination console user.")}
            let inputs=raw.map{file in
                let url=downloadedURL(file)
                return UploadPreparationInput(original:file,result:url,originalManifest:url.deletingLastPathComponent().appendingPathComponent("manifest.json"),unchangedOriginal:true)
            }
            recordLog("Upload","Restoring unchanged downloaded originals.")
            let expectedAccount=accounts.first
            let work=Task.detached(priority:.utility){try UploadLibrary.prepare(inputs,root:root,context:context,expectedAccount:expectedAccount)}
            return try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
        }
        var inputs:[UploadPreparationInput]=[]
        var external:[ExternalUploadInput]=[]
        for item in selected {
            guard let url=resultURL(item),AccountID.valid(item.account) else{throw WorkerError.invalid("Missing encrypted result or target account.")}
            external.append(ExternalUploadInput(result:url,account:item.account.lowercased()))
            var current=item,seen=Set<UUID>()
            while current.operation != .decrypt {
                guard seen.insert(current.id).inserted,current.targetTitleID==nil,
                    let id=current.sourceResultID,let parent=items.first(where:{$0.id==id}) else{break}
                current=parent
            }
            if current.operation == .decrypt,let owner=current.ownerID,owner.lowercased()==item.account.lowercased(),
                let originalID=current.sourceResultID,let original=downloadedFiles.first(where:{$0.id==originalID}) {
                let manifest=downloadedURL(original).deletingLastPathComponent().appendingPathComponent("manifest.json")
                inputs.append(UploadPreparationInput(original:original,result:url,originalManifest:manifest))
            }
        }
        guard let expectedAccount=external.first?.account,external.allSatisfy({$0.account==expectedAccount}) else {
            throw WorkerError.invalid("Select one game and one target account per transfer.")
        }
        uploadStatus="Preparing transfer catalogue and images…"
        recordLog("Upload",uploadStatus)
        let useOriginal=inputs.count==selected.count && inputs.first.map{first in first.original.title==title && inputs.allSatisfy{$0.originalManifest==first.originalManifest && $0.original.owner==first.original.owner && $0.original.title==first.original.title}}==true
        if useOriginal {
            let originals=inputs
            let work=Task.detached(priority:.utility){try UploadLibrary.prepare(originals,root:root,context:context,expectedAccount:expectedAccount)}
            return try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
        }
        let results=external
        let work=Task.detached(priority:.utility){try UploadLibrary.prepareExternal(results,title:title,root:root,context:context)}
        return try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
    }
    func downloadedURL(_ file:DownloadedFile)->URL {directory.appendingPathComponent(file.relativePath)}
    var saveInputLimit:Int {useLocalWorker ? WorkerClient.maxInput : WorkerClient.maxRemoteInput}
    func queueDownloaded(_ file:DownloadedFile) {
        guard !busy,queueAvailable else {return}
        do {
            guard file.size>0,file.size<=UInt64(saveInputLimit),!file.name.isEmpty,file.name != ".",file.name != "..",!file.name.contains("/"),!file.name.contains("\\") else {throw WorkerError.invalid("This file exceeds the selected worker's input limit or has an invalid name.")}
            let original=downloadedURL(file)
            guard let size=try original.resourceValues(forKeys:[.fileSizeKey]).fileSize,UInt64(size)==file.size else {throw WorkerError.invalid("Downloaded original missing or size changed.")}
            if items.contains(where:{$0.sourceResultID==file.id && $0.operation == .decrypt && $0.phase != QueueRecovery.savedInputPhase}) {status="This download is already queued for decryption.";return}
            let id=UUID(),folder=directory.appendingPathComponent(id.uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
            let local=folder.appendingPathComponent(file.name)
            do {
                try FileManager.default.copyItem(at:original,to:local)
                _=try DiskSaveIO.verifyDownloadedCopy(local,size:file.size,sha256:file.sha256)
                try FileManager.default.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication],ofItemAtPath:local.path)
                var item=Item(id:id,filename:"\(file.gameName) / \(file.name)",localPath:"\(id.uuidString)/\(file.name)",operation:.decrypt,account:"")
                item.sourceResultID=file.id
                appendToQueue(item)
                do{try persist()}catch{items.removeLast();throw error}
                operation = .decrypt
                status="Queued 1 downloaded save for decryption."
            } catch {try? FileManager.default.removeItem(at:folder);throw error}
        } catch {status=error.localizedDescription;queueAddFailureCount=1}
    }
    private func restoreDownloadedFiles() {
        struct StoredManifest:Decodable {let files:[DownloadedFile]}
        guard let folders=try? FileManager.default.contentsOfDirectory(at:downloadsRoot,includingPropertiesForKeys:[.isDirectoryKey],options:[.skipsHiddenFiles]) else {return}
        var recovered:[DownloadedFile]=[]
        for folder in folders {
            guard UUID(uuidString:folder.lastPathComponent) != nil,
                let bytes=try? Data(contentsOf:folder.appendingPathComponent("manifest.json")),
                let manifest=try? JSONDecoder().decode(StoredManifest.self,from:bytes) else {continue}
            for file in manifest.files {
                let expected="Downloads/\(folder.lastPathComponent)/\(file.id.uuidString)"
                guard file.relativePath==expected,FileManager.default.fileExists(atPath:directory.appendingPathComponent(expected).path) else {continue}
                recovered.append(file)
            }
        }
        downloadedFiles=recovered
    }
    @Published var pairingStatus = "" { didSet { recordLog("Pairing",pairingStatus) } }
    @Published var items: [Item] = []
    @Published private(set) var queueAddFailureCount=0
    @Published var status = "Ready" { didSet { queueAddFailureCount=0;recordLog("Activity",status) } }
    @Published var busy = false {didSet {if !busy {checkpointRevokedJobsIfIdle()}}}
    @Published private(set) var keepAwake = UserDefaults.standard.object(forKey:"keepAwakeDuringWork") as? Bool ?? true
    @Published private(set) var backgroundWork = UserDefaults.standard.object(forKey:"backgroundWork") as? Bool ?? true
    @Published private(set) var manualProcessingMode=QueueProcessingMode(rawValue:UserDefaults.standard.string(forKey:"queueProcessingMode") ?? "")
    var hasVerifiedPriority:Bool {
        guard garlicSavesAuthorizationState == .verified,
              let checked=accountStatusChecked,Date().timeIntervalSince(checked)<300 else{return false}
        return garlicSavesAccount?.activePriority() ?? false
    }
    var accountDefaultProcessingMode:QueueProcessingMode { .accountDefault(priority:hasVerifiedPriority) }
    @Published private(set) var loadCongested=false
    @Published private(set) var loadAvailable=false
    private var usesOfficialLoadPolicy:Bool {!useLocalWorker && workerOrigin==OnlineNetworkSettings.defaultOrigin}
    var fastProcessingLocked:Bool {
        useLocalWorker || !QueueProcessingMode.allowsFast(priority:hasVerifiedPriority,developerOverride:UpdateMonitor.shared.canOverrideFast)
    }
    var processingMode:QueueProcessingMode {
        if useLocalWorker {return .standard}
        return .preferred(priority:hasVerifiedPriority,manual:manualProcessingMode,developerOverride:UpdateMonitor.shared.canOverrideFast)
    }
    func refreshProcessingLoad()async {
        guard !useLocalWorker else{return}
        await UpdateMonitor.shared.refreshReadAccess()
        guard usesOfficialLoadPolicy else{return}
        let store=GarlicStatsStore.shared
        await store.refresh()
        loadCongested=store.congested
        loadAvailable=store.loadAvailable()
    }
    @Published private(set) var queueMessages:[UUID:QueueDisplayMessage]=[:]
    func setProcessingMode(_ mode:QueueProcessingMode) {
        guard !busy,!useLocalWorker,mode == .standard || !fastProcessingLocked else{return}
        // Selecting the account default restores automatic priority-based selection.
        if mode == accountDefaultProcessingMode {
            resetProcessingMode()
            return
        }
        manualProcessingMode=mode
        UserDefaults.standard.set(mode.rawValue,forKey:"queueProcessingMode")
    }
    func resetProcessingMode() {
        guard !busy else{return}
        manualProcessingMode=nil
        UserDefaults.standard.removeObject(forKey:"queueProcessingMode")
    }
    private var submissionRetryDate:Date {
        get {Date(timeIntervalSince1970:UserDefaults.standard.double(forKey:"workerSubmissionRetryDate"))}
        set {UserDefaults.standard.set(newValue.timeIntervalSince1970,forKey:"workerSubmissionRetryDate")}
    }
    func queueMessage(_ item:Item,privateMode:Bool=false)->String {
        if let message=queueMessages[item.id] {return message.text(privateMode:privateMode)}
        if QueueRecovery.isUnconfirmed(phase:item.phase,hasJob:item.job != nil) {return busy ? "Submitting…" : "Submission unconfirmed"}
        if item.phase=="local-interrupted" {return busy ? "Processing locally…" : "Local job interrupted · restart from input"}
        if item.phase=="known" && item.remoteJobUnavailable==true {return "Job unavailable · review required"}
        if item.phase=="known" {return busy ? "Accepted" : "Accepted · resumable"}
        return item.phase.capitalized
    }
    var queueAddFailureMessage:String {
        queueAddFailureCount==1 ? "Failed adding 1 save" : "Failed adding \(queueAddFailureCount) saves"
    }
    var visibleHostedQueuePositions:[String] {
        guard busy,runningOperation==operation,!useLocalWorker else{return []}
        return queueDisplayGroups(operation).compactMap { group in
            guard group.leader.job != nil,group.leader.phase=="known" else{return nil}
            let label=queueMessage(group.leader,privateMode:true)
            return label.hasPrefix("Queued ") ? label : nil
        }
    }
    var queueDisplayStatus:String {
        let pending=pendingQueue(operation)
        if !busy && status=="Ready" && !pending.isEmpty {
            if pending.contains(where:{QueueRecovery.isUnconfirmed(phase:$0.phase,hasJob:$0.job != nil)}) {
                return "Submission needs recovery. Resume accepted jobs or resolve the unconfirmed file below."
            }
            if pending.contains(where:{$0.phase=="known" && $0.remoteJobUnavailable==true}) {
                return "An accepted job is unavailable. Check the GarlicSaves dashboard before requeuing."
            }
            return "\(pending.count) save(s) waiting to resume."
        }
        return status
    }
    private func reportQueueItem(_ id:UUID,_ message:String,privateText:String?=nil) {
        let ids=items.first(where:{$0.id==id}).map{queueRemovalGroup($0)} ?? [id]
        let display=QueueDisplayMessage(detail:message,privateText:privateText ?? message)
        for member in ids where queueMessages[member] != display {queueMessages[member]=display}
    }
    private let workLease=WorkExecutionLease()
    private var expiredWork=false
    func setKeepAwake(_ value:Bool) {
        keepAwake=value;UserDefaults.standard.set(value,forKey:"keepAwakeDuringWork")
        UIApplication.shared.isIdleTimerDisabled=busy && foreground && value
    }
    func setBackgroundWork(_ value:Bool) {
        guard !busy else{return}
        backgroundWork=value;UserDefaults.standard.set(value,forKey:"backgroundWork")
    }
    @Published private(set) var logs: [ReportLine] = []
    // Local display details are intentionally memory-only. Persisted reports,
    // clipboard exports and feedback keep the existing redacted representation.
    private var localActivityDetails:[UUID:String]=[:]
    func activityDisplayText(_ line:ReportLine,privateMode:Bool)->String {
        guard !privateMode,let detail=localActivityDetails[line.id] else {
            return privateReport(line.localizedText(language:uiLanguage),enabled:privateMode)
        }
        let display=ReportLine(date:line.date,category:line.category,message:detail)
        return privateReport(display.localizedText(language:uiLanguage),enabled:false)
    }
    @Published private(set) var activityLogRetention=ActivityLogRetention(rawValue:UserDefaults.standard.string(forKey:"activityLogRetention") ?? "") ?? .threeHours
    private var activityLogCleanupTask:Task<Void,Never>?
    private var activityLogNeedsPersist=false
    private func persistActivityLogs() {
        do {
            if logs.isEmpty {
                if FileManager.default.fileExists(atPath:logFile.path) {try FileManager.default.removeItem(at:logFile)}
            } else {
                try JSONEncoder().encode(logs).write(to:logFile,options:[.atomic,.completeFileProtection])
            }
            activityLogNeedsPersist=false
        } catch {activityLogNeedsPersist=true}
    }
    func setActivityLogRetention(_ value:ActivityLogRetention) {
        activityLogRetention=value
        UserDefaults.standard.set(value.rawValue,forKey:"activityLogRetention")
        pruneActivityLogs()
        scheduleActivityLogCleanup()
    }
    private func pruneActivityLogs(now:Date=Date()) {
        let retained=activityLogRetention.retained(logs,now:now,date:{ $0.date })
        if retained.count != logs.count {
            logs=retained
            let ids=Set(retained.map(\.id))
            localActivityDetails=localActivityDetails.filter{ids.contains($0.key)}
            activityLogNeedsPersist=true
        }
        if activityLogNeedsPersist {persistActivityLogs()}
    }
    private func scheduleActivityLogCleanup() {
        activityLogCleanupTask?.cancel()
        activityLogCleanupTask=nil
        guard foreground,activityLogRetention == .threeHours else{return}
        activityLogCleanupTask=Task { [weak self] in
            while !Task.isCancelled {
                do {try await Task.sleep(for:.seconds(60))} catch {return}
                guard !Task.isCancelled else{return}
                self?.pruneActivityLogs()
                if self==nil {return}
            }
        }
    }
    @Published private(set) var theme = MobileTheme(rawValue:UserDefaults.standard.string(forKey:"mobileTheme") ?? "") ?? .chill
    @Published private(set) var localSkins=LocalSkins.load()
    @Published private(set) var skinStatus=""
    @Published private(set) var importingSkin=false
    var activeSkin:LocalSkin? {localSkins.selected}
    func reportSkinEvent(_ message:String) {
        skinStatus=message
        recordLog("Skins",message)
    }
    func importSkinFile(_ url:URL) {
        guard !importingSkin else{return}
        // Stage while the picker still owns the copied document.
        do {
            let staged=try LocalSkins.stage(url)
            importSkinBatch([staged],removeStaged:true)
        } catch {reportSkinEvent("Could not copy selected skin: "+error.localizedDescription)}
    }
    func prepareSkinFolder() {
        do {_=try LocalSkins.inbox()}
        catch {reportSkinEvent("Could not create Skins folder: "+error.localizedDescription)}
    }
    func importSkinFolder() {
        guard !importingSkin else{return}
        do {
            let urls=try LocalSkins.inboxFiles()
            guard !urls.isEmpty else {
                reportSkinEvent(DeviceCopy.text("No ZIP or JSON files found in Files → GarlicTransfer → Skins."))
                return
            }
            importSkinBatch(urls,removeStaged:false)
        } catch {reportSkinEvent("Could not read Skins folder: "+error.localizedDescription)}
    }
    private func importSkinBatch(_ urls:[URL],removeStaged:Bool) {
        guard !importingSkin else{return}
        importingSkin=true;reportSkinEvent("Reading \(urls.count) skin file(s)…")
        Task { [weak self] in
            defer{
                if removeStaged {for url in urls {try? FileManager.default.removeItem(at:url)}}
            }
            guard let self else{return}
            defer{self.importingSkin=false}
            var imported=0,duplicates=0,failures:[String]=[]
            for url in urls {
                do {
                    let skins=try await Task.detached(priority:.utility){try LocalSkins.read(url)}.value
                    var next=self.localSkins
                    var added=0,skipped=0
                    for skin in skins {
                        if next.skins.contains(where:{$0.definition==skin.definition && $0.mascot==skin.mascot}) {
                            skipped+=1;continue
                        }
                        // Upgrade a previously imported copy that lacked desktop brand artwork.
                        if skin.mascot != nil,skin.definition.brandLogo != nil,
                           let index=next.skins.firstIndex(where:{ old in
                               let x=old.definition,y=skin.definition
                               return old.mascot==nil && x.brandLogo==nil && x.name==y.name &&
                                   x.version==y.version && x.mode==y.mode && x.background==y.background &&
                                   x.card==y.card && x.accent==y.accent && x.button==y.button && x.mascot==y.mascot &&
                                   x.desktopLayout==y.desktopLayout && x.adjusted==y.adjusted
                           }) {
                            next.skins[index]=LocalSkin(id:next.skins[index].id,definition:skin.definition,mascot:skin.mascot)
                            added+=1;continue
                        }
                        guard next.skins.count<LocalSkins.capacity else{throw WorkerError.invalid("Up to 24 imported skins are supported. Remove an unused skin first.")}
                        next.skins.append(skin);added+=1
                    }
                    if added>0 {try next.persist();self.localSkins=next}
                    imported+=added;duplicates+=skipped
                } catch {failures.append(error.localizedDescription)}
            }
            var message="Imported \(imported) skin(s)."
            if duplicates>0 {message+=" \(duplicates) already imported."}
            if imported>0 {message+=" Tap a skin to apply."}
            if let first=failures.first {message+=" \(failures.count) file(s) failed: "+first}
            self.reportSkinEvent(message)
        }
    }
    func selectSkin(_ id:UUID) {
        guard let skin=localSkins.skins.first(where:{$0.id==id}) else{return}
        var next=localSkins;next.selectedID=id
        do {
            try next.persist();localSkins=next;resetCustomPalette()
            setAppearanceMode(skin.scheme == .light ? .light : .dark)
            skinStatus=skin.definition.adjusted ? "Applied with contrast adjustments for readability." : "Applied "+skin.definition.name+"."
        } catch {skinStatus=error.localizedDescription}
    }
    func removeSkin(_ id:UUID) {
        var next=localSkins
        next.skins.removeAll{$0.id==id}
        if next.selectedID==id {next.selectedID=nil}
        do {try next.persist();localSkins=next;skinStatus="Skin removed."}
        catch {skinStatus=error.localizedDescription}
    }
    @Published private(set) var appearanceMode=AppearanceMode(rawValue:UserDefaults.standard.string(forKey:"appearanceMode") ?? "") ?? .system
    @Published private(set) var customAccentHex:Int? = {
        guard let value=UserDefaults.standard.object(forKey:"customAccentHex") as? Int,(0...0xffffff).contains(value) else{return nil}
        return value
    }()
    @Published private(set) var customPalette:[String:Int] = {
        let stored=UserDefaults.standard.dictionary(forKey:"customThemePalette") as? [String:Int] ?? [:]
        return stored.filter{["button","background","card"].contains($0.key) && (0...0xffffff).contains($0.value)}
    }()
    func paletteColor(_ slot:String)->Color? {
        customPalette[slot].map{LocalSkin.color(UInt32($0))}
    }
    func setPaletteColor(_ slot:String,_ color:Color) {
        guard ["button","background","card"].contains(slot),let value=Self.colorHex(color) else{return}
        guard customPalette[slot] != Int(value) else{return}
        customPalette[slot]=Int(value)
        UserDefaults.standard.set(customPalette,forKey:"customThemePalette")
    }
    static func colorHex(_ color:Color,scheme:ColorScheme?=nil)->UInt32? {
        var red:CGFloat=0,green:CGFloat=0,blue:CGFloat=0,alpha:CGFloat=0
        let raw=UIColor(color)
        let resolved=scheme.map{raw.resolvedColor(with:UITraitCollection(userInterfaceStyle:$0 == .light ? .light : .dark))} ?? raw
        guard resolved.getRed(&red,green:&green,blue:&blue,alpha:&alpha) else{return nil}
        func channel(_ value:CGFloat)->UInt32 {UInt32((min(1,max(0,value))*255).rounded())}
        return (channel(red)<<16)|(channel(green)<<8)|channel(blue)
    }
    func resetCustomPalette() {
        resetCustomAccent()
        customPalette=[:]
        UserDefaults.standard.removeObject(forKey:"customThemePalette")
    }
    func exportPalette(name:String,scheme:ColorScheme,background:Color,card:Color,accent:Color,button:Color)throws->URL {
        guard let bg=Self.colorHex(background,scheme:scheme),let panel=Self.colorHex(card,scheme:scheme),
              let ink=Self.colorHex(accent,scheme:scheme),let action=Self.colorHex(button,scheme:scheme) else {
            throw WorkerError.invalid("Could not resolve theme colors.")
        }
        let mascot=activeSkin?.mascot
        let manifest=try SkinDefinition.exportPalette(name:name,mode:scheme == .light ? "light" : "dark",background:bg,card:panel,accent:ink,button:action,mascot:mascot != nil)
        var entries:[SaveOwner.HandoffEntry]=[.init(name:"skin.json",bytes:manifest)]
        if let mascot {entries.append(.init(name:"mascot.png",bytes:mascot))}
        let archive=try SaveOwner.storedZIP(entries,limit:2*1024*1024)
        let safeName=String(name.trimmingCharacters(in:.whitespacesAndNewlines).map{ $0.isLetter || $0.isNumber || $0=="-" || $0=="_" ? $0 : "-" }.prefix(40))
        let file=try LocalSkins.inbox().appendingPathComponent((safeName.isEmpty ? "Theme" : safeName)+"-"+String(UUID().uuidString.prefix(8))+".zip")
        try archive.write(to:file,options:.atomic)
        return file
    }
    var effectiveAccent:Color {
        guard let value=customAccentHex else{return activeSkin?.accent ?? theme.accent}
        return Color(red:Double((value>>16)&255)/255,green:Double((value>>8)&255)/255,blue:Double(value&255)/255)
    }
    func setAppearanceMode(_ mode:AppearanceMode) {
        appearanceMode=mode
        UserDefaults.standard.set(mode.rawValue,forKey:"appearanceMode")
    }
    func setCustomAccent(_ color:Color) {
        var red:CGFloat=0,green:CGFloat=0,blue:CGFloat=0,alpha:CGFloat=0
        guard UIColor(color).getRed(&red,green:&green,blue:&blue,alpha:&alpha) else{return}
        func channel(_ value:CGFloat)->Int {Int((min(1,max(0,value))*255).rounded())}
        let value=(channel(red)<<16)|(channel(green)<<8)|channel(blue)
        guard customAccentHex != value else{return}
        customAccentHex=value
        UserDefaults.standard.set(value,forKey:"customAccentHex")
    }
    func resetCustomAccent() {
        customAccentHex=nil
        UserDefaults.standard.removeObject(forKey:"customAccentHex")
    }
    @Published private(set) var runningOperation: GarlicCore.Operation?
    private var logFile: URL { directory.appendingPathComponent("diagnostic-log.json") }
    func setTheme(_ value:MobileTheme) {
        if activeSkin != nil {
            var next=localSkins;next.selectedID=nil
            do {try next.persist();localSkins=next}
            catch {skinStatus=error.localizedDescription;return}
        }
        theme=value
        UserDefaults.standard.set(value.rawValue,forKey:"mobileTheme")
        resetCustomPalette()
        if value == .neon {setAppearanceMode(.dark)}
    }
    var diagnosticCredentials:[String] {
        var values=items.compactMap { $0.job?.job_token }
        values.append(contentsOf:items.compactMap { $0.job?.job_id })
        if let credentials {
            values.append(credentials.worker_key)
            values.append(credentials.installation_id)
        }
        if let authorization {
            values.append(authorization.user_code)
            values.append(authorization.device_code)
        }
        return values
    }
    private func recordLog(_ category:String,_ message:String,hostedJobFingerprint:String?=nil,persist:Bool=true,localDetail:String?=nil) {
        guard !message.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{return}
        // Filter recognized secrets and personal details before shortening the log line.
        let safe=ReportLine.redact(privateReport(message.trimmingCharacters(in:.whitespacesAndNewlines),enabled:true))
        let line=ReportLine(date:Date(),category:category,message:safe,hostedJobFingerprint:hostedJobFingerprint)
        if category=="Volunteer worker" || category.hasPrefix("Volunteer worker ") {
            volunteerLogs.append(line)
            if volunteerLogs.count>500 {volunteerLogs.removeFirst(volunteerLogs.count-500)}
            persistVolunteerLogs()
            return
        }
        if category=="Upload" {
            if uploadLogs.last?.message==safe {return}
            uploadLogs.append(line)
            uploadHistory.append(line)
            if uploadLogs.count>500 {uploadLogs.removeFirst(uploadLogs.count-500)}
            if uploadHistory.count>500 {uploadHistory.removeFirst(uploadHistory.count-500)}
            persistUploadHistory()
            return
        }
        // Expire old entries before deduplication, so a repeated message
        // still becomes a fresh entry once the previous one expires.
        pruneActivityLogs(now:line.date)
        if let hostedJobFingerprint {
            if logs.contains(where:{$0.hostedJobFingerprint==hostedJobFingerprint && $0.message==safe}) {return}
        } else if logs.last?.category==category && logs.last?.message==safe {return}
        // Sanitize again before retaining the local display representation.
        // Never retain a raw credential or keep unredacted details on disk.
        let detail=PrivacyText.redactCredentials(localDetail ?? message,known:diagnosticCredentials)
        localActivityDetails[line.id]=String(detail.prefix(1000))
        logs.append(line)
        if persist {persistActivityLogs()}
    }
    private func recordHostedJobLogs(_ messages:[String],for id:UUID,running:Bool) {
        guard let item=items.first(where:{$0.id==id}),let job=item.job else{return}
        let fingerprint=SHA256.hash(data:Data((id.uuidString+":"+job.job_id).utf8)).map{String(format:"%02x",$0)}.joined()
        let members=remoteBatchMembers(item)
        let known=members.flatMap {entry in
            [URL(fileURLWithPath:entry.localPath).lastPathComponent,entry.filename,
             entry.sourceResultID?.uuidString ?? "",entry.job?.job_id ?? ""]
        }
        let names=[credentials?.username ?? ""]
        let safe=messages.map{
            let masked=PrivacyText.redact(PrivacyText.redactCredentials($0,known:known),names:names)
                .replacingOccurrences(of:#"(?i)\bsdimg_[A-Za-z0-9_.-]+"#,with:"[hidden]",options:.regularExpression)
            return privateReport(masked,enabled:true)
        }
        let lastLogID=logs.last?.id
        for (detail,message) in zip(messages,safe) {
            recordLog(item.operation.rawValue.capitalized,message,hostedJobFingerprint:fingerprint,persist:false,localDetail:detail)
        }
        if logs.last?.id != lastLogID {persistActivityLogs()}
        if running,let latest=messages.last {
            // Keep the live card consistent with the memory-only local activity
            // details. Privacy Mode still uses a fixed, non-identifying label.
            let detail=PrivacyText.redactCredentials(latest,known:diagnosticCredentials)
            reportQueueItem(id,String(detail.prefix(1000)),privateText:"Processing…")
        }
    }
    func clearLogs() {logs=[];localActivityDetails=[:];persistActivityLogs()}
    func clearUploadHistory() {
        guard canClearCache else{return}
        do {
            if FileManager.default.fileExists(atPath:uploadLogFile.path) {
                try FileManager.default.removeItem(at:uploadLogFile)
            }
            uploadHistory=[]
            resetUploadDisplay()
        } catch {cacheStatus="Could not clear upload history: "+error.localizedDescription}
    }
    var reportText:String {
        let version=AppBuild.display
        return "GarlicTransfer iOS \(version) | \(UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS") \(UIDevice.current.systemVersion)\n"+logs.map(\.text).joined(separator:"\n")
    }
    func currentBatch(_ op:GarlicCore.Operation)->[Item] {
        let matching=items.filter{$0.operation==op && $0.phase != QueueRecovery.savedInputPhase && $0.directUploadImport != true}
        guard let latest=matching.last else{return []}
        if let id=latest.batchID {return matching.filter{$0.batchID==id}}
        let incomplete=matching.filter{$0.phase != "done"}
        return incomplete.isEmpty ? matching : incomplete
    }
    func batchProgress(_ op:GarlicCore.Operation)->QueueBatchProgress {
        QueueBatchProgress(phases:currentBatch(op).map(\.phase))
    }
    @Published private var dismissedActivityBatches:[String:String] =
        UserDefaults.standard.dictionary(forKey:"dismissedActivityBatches") as? [String:String] ?? [:]
    private func completedActivityID(_ batch:[Item])->UUID? {
        QueueBatchProgress(phases:batch.map(\.phase)).completedDisplayID(batchID:batch.last?.batchID,lastItemID:batch.last?.id)
    }
    func activityBatch(_ op:GarlicCore.Operation)->[Item] {
        let batch=currentBatch(op)
        if let id=completedActivityID(batch),dismissedActivityBatches[op.rawValue]==id.uuidString {return []}
        return batch
    }
    func dismissCompletedActivityBatch(_ op:GarlicCore.Operation) {
        guard !busy,let id=completedActivityID(currentBatch(op)) else{return}
        dismissedActivityBatches[op.rawValue]=id.uuidString
        UserDefaults.standard.set(dismissedActivityBatches,forKey:"dismissedActivityBatches")
    }
    private func appendToQueue(_ item:Item) {
        var next=item
        let pending=items.indices.filter{items[$0].operation==item.operation && QueueRecovery.isActivePhase(items[$0].phase)}
        let batch=pending.compactMap{items[$0].batchID}.last ?? UUID()
        for i in pending {items[i].batchID=batch}
        next.batchID=batch;items.append(next)
    }
    func pendingQueue(_ op:GarlicCore.Operation)->[Item] {
        currentBatch(op).filter{$0.phase != "done"}
    }
    func remoteBatchMembers(_ item:Item)->[Item] {
        guard let leader=item.remoteBatchID else{return [item]}
        return items.filter{$0.remoteBatchID==leader}
    }
    func queueRemovalGroup(_ item:Item)->Set<UUID> {Set(remoteBatchMembers(item).map(\.id))}
    func visibleQueueJobs(_ op:GarlicCore.Operation)->[Item] {
        pendingQueue(op).filter{$0.remoteBatchID==nil || $0.remoteBatchID==$0.id}
    }
    func canRemoveQueueItem(_ item:Item)->Bool {
        !busy && queueAvailable && remoteBatchMembers(item).allSatisfy {
            QueueRecovery.canRemoveLocally(phase:$0.phase,hasOutput:$0.output != nil,hasDependents:!linkedSaveIDs($0.id).isEmpty)
        }
    }
    func removableQueueIDs(_ op:GarlicCore.Operation)->Set<UUID> {
        Set(pendingQueue(op).filter{canRemoveQueueItem($0) && $0.phase=="pending" && $0.job==nil}.map(\.id))
    }
    func canRetryFailedBatch(_ item:Item)->Bool {
        !busy && queueAvailable && remoteBatchMembers(item).allSatisfy {
            QueueRecovery.canRetryFailed(phase:$0.phase,hasJob:$0.job != nil,hasOutput:$0.output != nil) ||
            ($0.phase=="known" && $0.remoteJobUnavailable==true && $0.job != nil && $0.output==nil && garlicSavesAuthorizationState == .verified)
        }
    }
    func retryUnavailableJob(_ id:UUID)->Bool {
        items.first(where:{$0.id==id}).map{$0.phase=="known" && $0.remoteJobUnavailable==true} ?? false
    }
    func retryQueueLabel(_ id:UUID)->String {
        retryUnavailableJob(id) ? "Requeue unavailable job" : (retryUsesSingleEncryption(id) ? "Retry individually" : "Retry batch")
    }
    func retryQueueDescription(_ id:UUID)->String {
        if retryUnavailableJob(id) {
            return "GarlicSaves cannot find this accepted job. Check the dashboard first. Requeuing may create a duplicate job if the original still exists. Your saved inputs are kept."
        }
        return retryUsesSingleEncryption(id) ? "The server rejected this encryption batch. Requeue each save as an individual encryption job instead? Original files are kept." : "The server confirmed this batch failed. Requeue its saves for a new attempt? Original files are kept."
    }
    func retryUsesSingleEncryption(_ id:UUID)->Bool {
        guard let item=items.first(where:{$0.id==id}),item.operation == .encrypt else{return false}
        return remoteBatchMembers(item).count>1
    }
    func retryFailedBatch(_ id:UUID) {
        guard let item=items.first(where:{$0.id==id}),canRetryFailedBatch(item) else{return}
        let old=items
        let ids=queueRemovalGroup(item)
        let individual=retryUsesSingleEncryption(id)
        let unavailable=retryUnavailableJob(id)
        for index in items.indices where ids.contains(items[index].id) {
            items[index].phase="pending";items[index].job=nil;items[index].remoteJobUnavailable=nil;items[index].remoteBatchID=nil;items[index].remoteEncryptImage=nil
            if individual {items[index].retryEncryptIndividually=true}
        }
        do {
            try persist()
            for member in ids {queueMessages.removeValue(forKey:member)}
            status=unavailable ? "Saves requeued. Tap Start / resume queue." : (individual ? "Failed encryption batch requeued as individual saves. Tap Start / resume queue." : "Failed saves requeued. Tap Start / resume queue.")
            recordLog("Queue",unavailable ? "Explicitly requeued \(ids.count) saves from an unavailable accepted job. Inputs retained." : "Requeued \(ids.count) saves after confirmed worker failure. Original files retained.")
        } catch {items=old;status="Recovery failed: "+error.localizedDescription}
    }
    func canCancelQueueBatch(_ item:Item)->Bool {
        busy && queueAvailable && runningOperation==item.operation && item.phase != "failed" &&
        remoteBatchMembers(item).allSatisfy {
            QueueRecovery.canRemoveLocally(phase:$0.phase,hasOutput:$0.output != nil,hasDependents:!linkedSaveIDs($0.id).isEmpty)
        }
    }
    func cancelQueueBatch(_ id:UUID) async {
        guard let item=items.first(where:{$0.id==id}),canCancelQueueBatch(item),let running=task else{return}
        let ids=queueRemovalGroup(item)
        cancel()
        await running.value
        // The batch may have finished or changed while cancellation was being drained.
        // Never delete a completed result or a newly expanded remote batch.
        guard !busy else{return}
        guard let current=items.first(where:{$0.id==id}),queueRemovalGroup(current)==ids,
              canRemoveQueueItem(current) else {
            status="Queue paused. The selected batch changed; review it before removing."
            return
        }
        removeQueueItems(ids)
        if !items.contains(where:{ids.contains($0.id)}) && pendingQueue(item.operation).count>0 {status="Batch cancelled locally. Other saves are paused."}
    }
    func queueRemovalDescription(_ ids:Set<UUID>)->String {
        let selected=items.filter{ids.contains($0.id)}
        let warning=selected.contains{ $0.job != nil || $0.phase != "pending" }
        return localized(DeviceCopy.text("Remove \(selected.count) save(s) from this device's queue? Original files and completed results are kept."))+(warning ? " "+localized("A server job may already exist. This does not cancel it or recover its result.") : "")
    }
    func removeQueueItems(_ ids:Set<UUID>) {
        guard !busy,queueAvailable,!ids.isEmpty else{return}
        let removed=items.filter{ids.contains($0.id)}
        guard removed.count==ids.count,removed.allSatisfy({canRemoveQueueItem($0) && queueRemovalGroup($0).isSubset(of:ids)}) else {
            status="Cannot remove the selected queue items while work is active or if they have linked results."
            return
        }
        do {
            // The queue owns a private input copy, not the original or any
            // completed parent result. Commit the queue before deleting it.
            for item in removed {
                let parts=item.localPath.split(separator:"/",omittingEmptySubsequences:false)
                guard parts.count==2,parts[0]==Substring(item.id.uuidString),
                      !parts[1].isEmpty,parts[1] != ".",parts[1] != ".." else {
                    throw WorkerError.invalid("Invalid queued input path.")
                }
            }
            let previous=items
            items.removeAll{ids.contains($0.id)}
            do {try persist()} catch {items=previous;throw error}
            var failures=0
            for item in removed {
                let folder=directory.appendingPathComponent(item.id.uuidString,isDirectory:true)
                if FileManager.default.fileExists(atPath:folder.path) {
                    do {try FileManager.default.removeItem(at:folder)} catch {failures+=1}
                }
            }
            let count=removed.count
            let remaining=pendingQueue(operation).count
            status=remaining==0 ? "Ready" : "\(remaining) save(s) queued."
            if failures>0 {status="Removed \(count) queued save(s), but some private input copies could not be cleaned up."}
            recordLog("Queue","Removed \(count) local queue item(s). No remote cancellation requested. Original files and completed results kept. Cleanup warnings: \(failures).")
        } catch {status="Queue removal failed: "+error.localizedDescription;recordLog("Queue",status)}
    }
    var canQueueDownloads:Bool {!busy && queueAvailable}
    var queueableDownloads:[DownloadedFile] {
        let queued=Set(items.filter{$0.operation == .decrypt && $0.phase != QueueRecovery.savedInputPhase}.compactMap(\.sourceResultID))
        return downloadedFiles.filter{file in
            file.size>0 && file.size<=UInt64(saveInputLimit) && !queued.contains(file.id)
        }
    }
    func queueDownloads(_ ids:Set<UUID>) {
        guard canQueueDownloads else{return}
        let candidates=queueableDownloads.filter{ids.contains($0.id)},before=items.count
        guard !candidates.isEmpty else{return}
        for file in candidates {queueDownloaded(file)}
        let added=items.count-before
        status=added==1 ? "Queued 1 downloaded save for decryption." : "Queued \(added) downloaded saves for decryption."
        queueAddFailureCount=max(0,candidates.count-added)
        if queueAddFailureCount>0 {
            recordLog("Queue",queueAddFailureCount==1 ? "Failed adding 1 save" : "Failed adding \(queueAddFailureCount) saves")
        }
    }
    @Published private(set) var completedBatchExport:URL?
    @Published private(set) var completedBatchExportStatus=""
    func exportCompletedImages(_ ids:Set<UUID>,operation op:GarlicCore.Operation){
        guard !busy,!publishingFiles,!ids.isEmpty,op != .decrypt else{return}
        completedBatchExport=nil;completedBatchExportStatus="Creating combined ZIP…"
        launch(localHelperControl:true){[self] in
            do{
                let chosen=currentBatch(op).filter{ids.contains($0.id) && $0.phase=="done"}
                let sources=chosen.compactMap{resultURL($0)}
                guard chosen.count==ids.count,sources.count==chosen.count else{throw WorkerError.invalid("Selected completed saves are unavailable.")}
                let staging=try makeSaveIOStaging()
                defer{try? FileManager.default.removeItem(at:staging)}
                let zip=staging.appendingPathComponent("combined.zip")
                let work=Task.detached(priority:.utility){try DiskSaveIO.exportEncryptedBatch(sources,to:zip,staging:staging)}
                try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                try Task.checkCancellation()
                let exported=try await publicLibrary.writeWorkspaceExport(zip,name:op.rawValue.capitalized+" Batch")
                completedBatchExport=exported
                completedBatchExportStatus=DeviceCopy.text("Exported \(chosen.count) saves to Files → GarlicTransfer → Exports.")
                status=completedBatchExportStatus
            }catch{
                completedBatchExportStatus=error is CancellationError ? "Batch export cancelled." : "Batch export failed: "+error.localizedDescription
                throw error
            }
        }
    }
    func exportResults(_ op:GarlicCore.Operation)->[URL] {
        items.filter{$0.operation==op && $0.phase=="done"}.compactMap{resultURL($0)}
    }
    private lazy var api = WorkerClient(origin:workerOrigin,proxy:OnlineNetworkSettings.savedProxy,credentials:credentials)
    private var task: Task<Void,Never>?
    private var probeGeneration = UUID()
    private var discoveryTask:Task<Void,Never>?
    private var pairedProbeTask:Task<Void,Never>?
    private var automaticDiscovery=false
    private var jbConfigurationScopes=Set<UUID>()
    @Published private(set) var autoReconnect = UserDefaults.standard.object(forKey:"autoReconnectPS5") as? Bool ?? true
    private var reconnectLoop: Task<Void,Never>?
    private var foreground = false
    private var preferredHost: String? {
        let defaults=UserDefaults.standard
        let host=defaults.string(forKey:"lastPS5HostID")
        if let host,!ConsoleInfo.isTransferSource(hostID:host) {return host.lowercased()}
        if let paired=defaults.string(forKey:"lastPairedPS5HostID"),!ConsoleInfo.isTransferSource(hostID:paired) {return paired.lowercased()}
        return nil
    }
    private var nextProbe = Date.distantPast
    private var pairedProbeMisses=0
    private func probePairedConsole(_ selected:LocatedConsole) {
        guard jbConfigurationScopes.isEmpty,pairedProbeTask==nil else{return}
        let generation=probeGeneration
        let host=selected.info.hostID.lowercased(),ip=selected.ip
        pairedProbeTask=Task { [weak self] in
            let match=(try? await LANDiscovery.scanAsync(manualIP:ip,cachedIP:nil,responseWindow:2.5))?.first(where:{$0.info.hostID.lowercased()==host})
            guard !Task.isCancelled,let self else{return}
            self.pairedProbeTask=nil
            guard self.foreground,self.autoReconnect,!self.busy,!self.searching,!self.pairing,!self.uploadReviewActive,
                  self.probeGeneration==generation,self.selectedConsole?.info.hostID.lowercased()==host,
                  self.selectedConsole?.ip==ip,ConsoleApprovalStore.exists(host) else{return}
            if let match {
                self.pairedProbeMisses=0
                self.selectedConsole=match
                self.console="\(match.info.name) · Paired"
                self.nextProbe=Date().addingTimeInterval(15)
            } else {
                self.pairedProbeMisses+=1
                self.nextProbe=Date().addingTimeInterval(5)
                if self.pairedProbeMisses>=2 {
                    self.pairedProbeMisses=0
                    self.selectedConsole=nil
                    self.discover(automatic:true)
                }
            }
        }
    }
    // The JB helper has its own independent discovery and direct-IP checks.
    // Suspend only automatic transfer-console probes while configuring it.
    // Generation invalidation prevents a cancelled probe from publishing
    // stale results or clearing the state of a later explicit discovery.
    func beginJBConfiguration(_ scope:UUID) {
        guard jbConfigurationScopes.insert(scope).inserted,jbConfigurationScopes.count==1 else{return}
        pairedProbeTask?.cancel();pairedProbeTask=nil
        if searching && automaticDiscovery {
            probeGeneration=UUID()
            discoveryTask?.cancel();discoveryTask=nil
            automaticDiscovery=false
            searching=false
            if selectedConsole==nil {console="Not connected"}
        }
    }
    func endJBConfiguration(_ scope:UUID) {
        guard jbConfigurationScopes.remove(scope) != nil,jbConfigurationScopes.isEmpty else{return}
        nextProbe=Date().addingTimeInterval(selectedConsole == nil ? 5 : 15)
    }
    private var lastFullScan = Date.distantPast
    func setAutoReconnect(_ enabled:Bool) {
        autoReconnect=enabled
        UserDefaults.standard.set(enabled,forKey:"autoReconnectPS5")
        setForeground(foreground)
    }
    func setForeground(_ active:Bool) {
        foreground=active
        UIApplication.shared.isIdleTimerDisabled=active && busy && keepAwake
        if active {pruneActivityLogs()}
        monitorFreeQueue(active)
        scheduleActivityLogCleanup()
        reconnectLoop?.cancel()
        reconnectLoop=nil
        if !active || !autoReconnect {
            pairedProbeTask?.cancel();pairedProbeTask=nil
            if !active || automaticDiscovery {
                discoveryTask?.cancel()
            }
            return
        }
        pairedProbeMisses=0
        nextProbe = selectedConsole == nil ? .distantPast : Date().addingTimeInterval(15)
        reconnectLoop=Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.jbConfigurationScopes.isEmpty && !self.uploadReviewActive && !self.busy && !self.searching && !self.pairing && Date() >= self.nextProbe {
                    if let selected=self.selectedConsole,ConsoleApprovalStore.exists(selected.info.hostID) {
                        self.probePairedConsole(selected)
                    } else {self.discover(automatic:true)}
                }
                do { try await Task.sleep(for:.seconds(2)) } catch { return }
            }
        }
    }
    var canClearCache:Bool {!busy && !searching && !pairing && !publishingFiles}
    @Published private(set) var cacheStatus=""
    func clearLocalCache() {
        guard canClearCache else{return}
        // Only explicitly regenerable app-owned data. Never touch queue
        // checkpoints, original downloads, results, accounts or receipts.
        let fm=FileManager.default
        let targets=[directory.appendingPathComponent("UploadStaging",isDirectory:true),
                     directory.appendingPathComponent("FilePublicationStaging",isDirectory:true),saveIOStagingRoot]
        var failures=0
        for url in targets {
            if fm.fileExists(atPath:url.path) {
                do {try fm.removeItem(at:url)} catch {failures+=1}
            }
        }
        do {
            if fm.fileExists(atPath:uploadLogFile.path){try fm.removeItem(at:uploadLogFile)}
            uploadHistory=[]
            resetUploadDisplay()
        } catch {failures+=1}
        URLCache.shared.removeAllCachedResponses()
        cacheStatus=failures==0 ? "Local cache and upload logs cleared. PS5 metadata and pairing retained." : "Cache partially cleared. Some temporary files could not be removed."
        recordLog("Cache",cacheStatus)
    }
    private var metadataResetHost:String? {selectedConsole?.info.hostID ?? preferredHost}
    var canResetPS5Metadata:Bool {
        canClearCache && metadataResetHost != nil
    }
    func resetPS5Metadata() {
        guard canResetPS5Metadata,let host=metadataResetHost else{return}
        do {
            let folder=try ConsoleUploadContext.folder(root:downloadsRoot,host:host)
            let fm=FileManager.default
            if fm.fileExists(atPath:folder.path) {try fm.removeItem(at:folder)}
            cacheStatus="PS5 metadata reset. Browse the PS5 save list once before uploading again."
        } catch {
            cacheStatus="Could not reset PS5 metadata: "+error.localizedDescription
        }
        recordLog("Cache",cacheStatus)
    }
    private var directory: URL { FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("GarlicTransfer",isDirectory:true) }
    private lazy var publicLibrary=PublicSaveLibrary(privateRoot:directory)
    private var didPublishExisting=false
    @Published private(set) var publishingFiles=false
    @Published private(set) var filesStatus=DeviceCopy.text("Completed saves are copied to Files → GarlicTransfer. Decrypted console saves are grouped by game.")
    func publishExistingFiles(once:Bool=false) {
        guard !publishingFiles, !once || !didPublishExisting else{return}
        didPublishExisting=true
        publishingFiles=true
        let downloads=downloadedFiles
        let results=items.filter{$0.phase=="done"}
        Task { [weak self] in
            guard let self else{return}
            defer{self.publishingFiles=false}
            do {try await self.publicLibrary.initialize()}
            catch {self.filesStatus=error.localizedDescription;self.recordLog("Files",self.filesStatus);return}
            var failures=0
            for file in downloads {if !(await self.publishDownload(file)) {failures+=1}}
            for item in results {if !(await self.publishResult(item)) {failures+=1}}
            self.filesStatus=failures==0 ? "Files folders ready. Decrypted saves are grouped by game or import batch. Moved or deleted copies are not recreated." : "Files updated with \(failures) publication warnings. See Activity Log."
        }
    }
    @discardableResult private func publishDownload(_ file:DownloadedFile) async -> Bool {
        do {
            let batch=downloadedURL(file).deletingLastPathComponent().lastPathComponent
            try await publicLibrary.publishDownload(id:file.id,source:downloadedURL(file),filename:file.name,game:file.gameName,titleID:file.title,owner:file.displayOwner,batch:batch)
            return true
        } catch {recordLog("Files","Download copy failed: \(error.localizedDescription)");return false}
    }
    // Use the original console title ID, not the display filename, to
    // group slots belonging to the same game. Imported files lack that
    // metadata; group those by the actual queue batch instead.
    private func decryptedGroup(_ item:Item)->String? {
        guard item.operation == .decrypt else{return nil}
        if let download=downloadedFiles.first(where:{$0.id==item.sourceResultID}) {
            return "\(download.gameName.prefix(55)) - \(download.title)"
        }
        if let batch=item.batchID {return "Imported batch - "+batch.uuidString}
        return "Imported saves"
    }
    @discardableResult private func publishResult(_ item:Item) async -> Bool {
        guard let url=resultURL(item) else{return false}
        do {
            if item.operation == .decrypt,let group=decryptedGroup(item) {
                let slot=downloadedFiles.first(where:{$0.id==item.sourceResultID})?.name ?? item.filename
                try await publicLibrary.publishWorkspace(id:item.id,source:url,label:item.filename,gameGroup:group,slot:slot)
                return true
            }
            if let warning=try await publicLibrary.publishResult(id:item.id,source:url,operation:item.operation.rawValue,label:item.filename,gameGroup:decryptedGroup(item),regionTitle:item.targetTitleID) {
                recordLog("Files",warning);filesStatus=warning;return false
            }
            return true
        } catch {recordLog("Files","Result copy failed: \(error.localizedDescription)");filesStatus="Some results could not be copied. Use Publish existing saves in Settings.";return false}
    }
    private func receivedDownloads(_ files:[DownloadedFile]) async {
        downloadedFiles.append(contentsOf:files)
        workLease.subtitle("Downloaded \(files.count) files. Select more saves or finish.")
        if UIApplication.shared.isProtectedDataAvailable {for file in files {await publishDownload(file)}}
    }
    private var checkpoint: URL { directory.appendingPathComponent("queue.json") }
    private var acceptanceReceipt:URL {directory.appendingPathComponent("queue-acceptance.json")}
    private var acceptanceNeedsCheckpoint=false
    private var accountsFile: URL { directory.appendingPathComponent("psn-accounts.json") }
    init() {
        if UserDefaults.standard.object(forKey:"useLocalTransferOracle")==nil {
            UserDefaults.standard.set(useLocalTransferOracle,forKey:"useLocalTransferOracle")
        }
        do {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
            if FileManager.default.fileExists(atPath:checkpoint.path) {
                items=try JSONDecoder().decode([Item].self,from:Data(contentsOf:checkpoint))
                if FileManager.default.fileExists(atPath:acceptanceReceipt.path) {
                    let receipt=try JSONDecoder().decode(QueueSubmissionCheckpoint.Acceptance.self,from:Data(contentsOf:acceptanceReceipt))
                    if let recovered=try receipt.applying(to:items) {
                        items=recovered
                        acceptanceNeedsCheckpoint=true
                    }
                }
                QueueResultCommit.removeUnreferenced(in:directory,ids:items.map(\.id),outputs:Set(items.compactMap(\.output)))
            }
        } catch { status = "Cannot read queue: \(error.localizedDescription)"; queueAvailable = false }
        do {
            if FileManager.default.fileExists(atPath:accountsFile.path) {
                psnAccounts = try JSONDecoder().decode(PSNAccounts.self,from:Data(contentsOf:accountsFile))
                psnAccounts.selectDefault()
            }
        } catch {
            accountsAvailable = false
            accountsError = "Saved accounts could not be read. Existing data was preserved."
        }
        // Staging never contains the sole copy of a queued save or accepted job.
        try? FileManager.default.removeItem(at:saveIOStagingRoot)
        try? FileManager.default.removeItem(at:directory.appendingPathComponent("UploadStaging",isDirectory:true))
        restoreDownloadedFiles()
        let defaults=UserDefaults.standard
        if let cached=defaults.string(forKey:"lastPS5HostID"),ConsoleInfo.isTransferSource(hostID:cached) {
            // Recover from an earlier build selecting the desktop source.
            // Do not delete any Keychain approvals or downloaded saves.
            defaults.removeObject(forKey:"lastPS5HostID")
            defaults.removeObject(forKey:"lastPS5IPv4")
        }
        consoleIP=defaults.string(forKey:"lastPS5IPv4") ?? ""
        if FileManager.default.fileExists(atPath:volunteerLogFile.path) {
            do {volunteerLogs=Array(try JSONDecoder().decode([ReportLine].self,from:Data(contentsOf:volunteerLogFile)).suffix(500))}
            catch {volunteerLogStorageError=true}
        }
        if let bytes=try? Data(contentsOf:uploadLogFile),let saved=try? JSONDecoder().decode([ReportLine].self,from:bytes) {
            uploadHistory=Array(saved.filter{$0.category=="Upload"}.suffix(500))
        }
        if let bytes=try? Data(contentsOf:logFile),let saved=try? JSONDecoder().decode([ReportLine].self,from:bytes) {
            let oldUploads=saved.filter{$0.category=="Upload"}
            let known=Set(uploadHistory.map(\.id))
            if !oldUploads.isEmpty {
                uploadHistory=Array((oldUploads.filter{!known.contains($0.id)}+uploadHistory).sorted{$0.date<$1.date}.suffix(500))
                persistUploadHistory()
            }
            logs=saved.filter{$0.category != "Upload"}
            // Persist migration and time-based pruning without touching uploads.
            activityLogNeedsPersist = !oldUploads.isEmpty
        }
        pruneActivityLogs()
        recordLog("App","Opened")
        checkpointRevokedJobsIfIdle()
    }
    func canSaveAccount(id:UUID?,allowDownloadSession:Bool=false)->Bool {
        PSNAccountWritePolicy.allowsSave(accountsAvailable:accountsAvailable,busy:busy,downloading:downloading,phase:downloadPhase,adding:id==nil,allowDownloadSession:allowDownloadSession)
    }
    private func commitAccounts(_ next: PSNAccounts,allowDownloadAddition:Bool=false) throws {
        guard accountsAvailable else {throw WorkerError.invalid("Saved accounts could not be read. Existing data was preserved.")}
        guard !busy || (allowDownloadAddition && canSaveAccount(id:nil,allowDownloadSession:true)) else {
            throw WorkerError.invalid("Saved accounts are unavailable or a job is active.")
        }
        try JSONEncoder().encode(next).write(to:accountsFile,options:[.atomic,.completeFileProtection])
        psnAccounts = next
        accountsError = nil
    }
    func saveAccount(id: UUID?, name: String, accountID: String,allowDownloadSession:Bool=false) throws {
        var next = psnAccounts
        try next.save(id:id,name:name,accountID:accountID)
        try commitAccounts(next,allowDownloadAddition:allowDownloadSession && id==nil)
    }
    func selectAccount(_ id: UUID?) {
        do {
            var next = psnAccounts
            try next.select(id)
            try commitAccounts(next)
        } catch { accountsError = error.localizedDescription }
    }
    func setDefaultAccount(_ id:UUID) {
        do {
            var next=psnAccounts
            try next.setDefault(id)
            try commitAccounts(next)
        } catch {accountsError=error.localizedDescription}
    }
    func removeAccount(_ id: UUID) {
        do {
            var next = psnAccounts
            next.remove(id)
            try commitAccounts(next)
        } catch { accountsError = error.localizedDescription }
    }
    private var queueAvailable = true
    private func persist(_ replacement:[Item]?=nil) throws { guard queueAvailable else { throw WorkerError.invalid("Queue could not be opened") }; try JSONEncoder().encode(replacement ?? items).write(to:checkpoint,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication]) }
    private func flushAcceptedJobCheckpoint()throws {
        if acceptanceNeedsCheckpoint {
            try persist()
            acceptanceNeedsCheckpoint=false
        }
        // Remove a stale receipt before reusing any queue IDs for a new POST.
        do {try FileManager.default.removeItem(at:acceptanceReceipt)}
        catch let error as CocoaError where [.fileNoSuchFile,.fileReadNoSuchFile].contains(error.code) {}
    }
    private func launch(localImport:Bool=false,localHelperControl:Bool=false,usesLocalHelper:Bool=false,_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy=true;expiredWork=false
        UIApplication.shared.isIdleTimerDisabled=foreground && keepAwake
        // Local picker imports should not request a continued processing
        // task while the document browser is dismissing.
        if backgroundWork && !localImport {
            workLease.start(onStatus:{[weak self] message in
                self?.recordLog("Background",message)
            },onExpire:{[weak self] _ in
                guard let self,self.busy else{return}
                self.expiredWork=true
                // Expiration always pauses work. Only an explicit Start / resume
                // queue action may restart polling or submit pending work.
                self.recordLog("Background","Execution expired. Preserving completed work and known job IDs.")
                self.task?.cancel()
            })
        }
        task=Task { [weak self] in
            guard let self else{return}
            var success=false
            defer {
                self.workLease.finish(success:success)
                UIApplication.shared.isIdleTimerDisabled=false
                self.busy=false;self.task=nil
            }
            do {
                try await work()
                try Task.checkCancellation()
                success=true
            } catch is CancellationError {
                self.status=localImport ? "Import cancelled. Any saves already queued are preserved. Select the remaining files again." : (self.expiredWork ? "Background time ended. Completed saves and known jobs are preserved. Tap Start / resume queue to continue." : "Paused. Known jobs can resume.")
                if localImport {self.recordLog("Import",self.status)}
            } catch {
                self.status=localImport ? "Import failed: "+error.localizedDescription : error.localizedDescription
                if localImport {self.recordLog("Import",self.status)}
            }
            if usesLocalHelper && !localImport && !localHelperControl {await self.finishLocalWork()}
        }
    }
    func diagnosticsQueueCheck()->DiagnosticCheck {
        guard queueAvailable else{return .init(title:"Queue checkpoint",state:"Fail",detail:"Queue could not be opened. Do not delete queue files.")}
        do {
            if FileManager.default.fileExists(atPath:checkpoint.path) {
                let decoded=try JSONDecoder().decode([Item].self,from:Data(contentsOf:checkpoint))
                return .init(title:"Queue checkpoint",state:"Pass",detail:"Existing checkpoint decoded; \(decoded.count) entries. Recovery after interruption not simulated.")
            }
            return .init(title:"Queue checkpoint",state:items.isEmpty ? "Info" : "Warning",detail:"No persisted checkpoint found.")
        }catch{return .init(title:"Queue checkpoint",state:"Fail",detail:"Existing queue checkpoint could not be decoded.")}
    }
    func diagnosticsPairingCheck()->DiagnosticCheck {
        guard let selected=selectedConsole else{return .init(title:"Pairing",state:"Not tested",detail:"Select the regular transfer PS5 first.")}
        let saved=ConsoleApprovalStore.exists(selected.info.hostID)
        return .init(title:"Pairing",state:saved ? "Pass" : "Warning",detail:saved ? "Saved approval exists; live handshake not verified by this check." : "No saved approval; use the explicit pairing test.")
    }
    func diagnosticsLocalSave(_ url:URL){
        guard !busy,!searching,!volunteerMayBeRunning,let config=localConfig else{return}
        launch(localHelperControl:true){[self] in
            let start=Date()
            TesterDiagnosticsStore.shared.add("Disposable local decrypt test started")
            let access=url.startAccessingSecurityScopedResource()
            defer{if access{url.stopAccessingSecurityScopedResource()}}
            do {
                let session=LocalJBSession(configuration:.init(ip:config.ip,hostID:config.hostID,manual:config.manual,limit:config.limit,loaderPort:config.loaderPort,autoDeploy:false))
                let staging=try makeSaveIOStaging()
                defer{try? FileManager.default.removeItem(at:staging)}
                let result=try await session.process(operation:.decrypt,account:"",file:url,targetTitle:nil,destination:staging.appendingPathComponent("result.zip"))
                TesterDiagnosticsStore.shared.capture("Disposable save",rows:[.init(title:"Local decrypt",state:"Pass",detail:"Worker returned a ZIP (\(result) bytes). Output discarded; in-game validity not tested.")],started:start)
                status="Disposable diagnostic decrypt passed."
            }catch{
                TesterDiagnosticsStore.shared.capture("Disposable save",rows:[.init(title:"Local decrypt",state:error is CancellationError ? "Not tested" : "Fail",detail:error is CancellationError ? "Cancelled" : PrivacyText.redact(error.localizedDescription))],started:start)
                throw error
            }
        }
    }
    func cancel() {task?.cancel()}
    private func prepareWorkingFiles(_ batch:[Item])throws {
        // Existing installs used complete protection. Only job data needed
        // by active work is migrated; Keychain and account records stay locked.
        let fm=FileManager.default
        let protection:[FileAttributeKey:Any]=[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication]
        for item in batch where item.phase != "done" {
            let input=directory.appendingPathComponent(item.localPath)
            try fm.setAttributes(protection,ofItemAtPath:input.deletingLastPathComponent().path)
            if fm.fileExists(atPath:input.path) {try fm.setAttributes(protection,ofItemAtPath:input.path)}
        }
        if fm.fileExists(atPath:checkpoint.path) {try fm.setAttributes(protection,ofItemAtPath:checkpoint.path)}
    }
    func authorize() {
        guard !busy else{return}
        guard checkpointRevokedJobsIfIdle() else {
            authorizationFeedback="Open the existing queue before changing authorization."
            return
        }
        launch { [self] in
            authorizationFeedback=nil
            guard queueAvailable else {
                let error=WorkerError.invalid("Open the existing queue before changing authorization.")
                authorizationFeedback=error.localizedDescription
                throw error
            }
            let previous=credentials
            let bound=items.filter{item in
                item.phase != "done" && (item.job != nil || item.remoteBatchID != nil || item.remoteEncryptImage != nil || item.phase=="submitting" || item.phase=="known" || item.phase=="failed")
            }
            authorizationInProgress=true;authorizationFeedback=nil
            invalidateAccountStatus(preserveRejection:true)
            defer{authorization=nil;authorizationInProgress=false}
            do {
            // Device-code requests must be independent of the revoked client's
            // active requests, connection state and installation credentials.
            let authorizationClient=WorkerClient(origin:workerOrigin,proxy:OnlineNetworkSettings.savedProxy)
            status="Requesting authorization"
            let code=try await authorizationClient.authorize()
            authorization=code
            status="Approve the displayed code in Safari"
            let replacement=try await authorizationClient.waitForAuthorization(code)
            authorization=nil
            status="Checking account…"
            let missing=try await authorizationClient.verifyReplacement(replacement,previous:previous,jobs:bound.compactMap(\.job),
                                            hasBoundWork:!bound.isEmpty,hasUnidentifiedWork:bound.contains(where:{$0.job==nil}),allowMissingJobs:true)
            try Task.checkCancellation()
            // Retain every job ID and token. Persist review flags before changing
            // credentials. A successful approval is not proof of job migration.
            let before=items
            let boundIDs=Set(bound.map(\.id))
            for index in items.indices where boundIDs.contains(items[index].id) {
                if let job=items[index].job {
                    items[index].remoteJobUnavailable=missing.contains(job) ? true : nil
                }
            }
            do {try persist()} catch {items=before;throw error}
            try Keychain.save(replacement,origin:workerOrigin)
            // Only a different approved credential can clear rejection without
            // a successful live account check. An unchanged key stays blocked.
            if previous?.worker_key != replacement.worker_key || previous?.installation_id != replacement.installation_id {
                revocationCleanupPending=false
                UserDefaults.standard.removeObject(forKey:"garlicRevocationCleanupPending")
            }
            invalidateAccountStatus(preserveRejection:revocationCleanupPending);credentials=replacement;authorization=nil;status="Authorized"
            api=WorkerClient(origin:workerOrigin,proxy:OnlineNetworkSettings.savedProxy,credentials:replacement)
            await refreshAccountStatus(force:true,duringAuthorization:true)
            if accountStatusRejected {status=GarlicSavesAuthorizationState.reauthorizeMessage}
            else if garlicSavesAuthorizationState == .verified {status="Authorized"}
            else {status="Not verified"}
            } catch {
                if !(error is CancellationError) {authorizationFeedback=error.localizedDescription}
                // No account request is active after an interrupted approval.
                // Retain any confirmed rejection and the current credentials.
                if garlicSavesAccount==nil {accountStatusUnavailable=true}
                throw error
            }
        }
    }
    func reportImportEvent(_ message:String) {
        status=message
        recordLog("Import",message)
    }
    func importTarget(for op:GarlicCore.Operation)throws->String {
        guard !busy,queueAvailable else{throw WorkerError.invalid("Finish active work or check queue availability before importing.")}
        return op == .decrypt ? "" : try psnAccounts.target(manual:account)
    }
    @Published private(set) var uploadImportStatus=""
    func importUploadImages(_ urls:[URL],account:String) {
        guard canManageSaves,!urls.isEmpty,AccountID.valid(account),account != "0000000000000000" else{return}
        let scoped=urls.filter{$0.startAccessingSecurityScopedResource()}
        uploadImportStatus="Preparing selected files…"
        launch(localImport:true) { [self] in
            defer{scoped.forEach{$0.stopAccessingSecurityScopedResource()}}
            var added:[Item]=[],created:[URL]=[]
            let session=UUID(),date=Date()
            var committed=false
            defer{if !committed {for folder in created {try? FileManager.default.removeItem(at:folder)}}}
            do {
                for url in urls {
                    try Task.checkCancellation()
                    let staging=try makeSaveIOStaging()
                    defer{try? FileManager.default.removeItem(at:staging)}
                    let work=Task.detached(priority:.utility){
                        let snapshot=try SaveImportSnapshot.copy(url,into:staging)
                        return try SaveOwner.prepareUploadImports(snapshot,staging:staging)
                    }
                    let entries=try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                    for entry in entries {
                        try Task.checkCancellation()
                        let id=UUID(),folder=directory.appendingPathComponent(id.uuidString,isDirectory:true)
                        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
                        created.append(folder)
                        let image=folder.appendingPathComponent("input.bin")
                        let archive=folder.appendingPathComponent("imported.zip")
                        try FileManager.default.copyItem(at:entry.image,to:image)
                        try FileManager.default.copyItem(at:entry.archive,to:archive)
                        for local in [image,archive] {
                            try FileManager.default.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication],ofItemAtPath:local.path)
                        }
                        var item=Item(id:id,filename:entry.name,localPath:"\(id.uuidString)/input.bin",operation:.resign,account:account)
                        item.phase="done";item.output="\(id.uuidString)/imported.zip"
                        item.directUploadImport=true;item.importSessionID=session;item.importedAt=date;item.completedAt=date
                        added.append(item)
                    }
                }
                try Task.checkCancellation()
                let replacement=items+added
                try persist(replacement)
                items=replacement;committed=true
                uploadImportStatus="Imported \(added.count) encrypted saves."
                recordLog("Import",uploadImportStatus)
                if UIApplication.shared.isProtectedDataAvailable {
                    for item in added {await publishResult(item)}
                }
            } catch {
                uploadImportStatus=error is CancellationError ? "File selection cancelled." : "Import failed: "+error.localizedDescription
                throw error
            }
        }
    }
    func importFiles(_ urls:[URL],operation op:GarlicCore.Operation,target:String) {
        guard !busy,queueAvailable,!urls.isEmpty else {reportImportEvent("No files imported, finish active work or select files again.");return}
        guard op == .decrypt ? target.isEmpty : AccountID.valid(target) else {
            reportImportEvent("Import target validation failed after file selection. Choose a saved account again.");return
        }
        operation=op
        // Acquire access synchronously in the picker callback and retain
        // it through all asynchronous reads, even if the picker dismisses.
        let scoped=urls.filter{$0.startAccessingSecurityScopedResource()}
        status="Preparing selected files…"
        launch(localImport:true) { [self] in
            defer{scoped.forEach{$0.stopAccessingSecurityScopedResource()}}
            recordLog("Import","Selected \(urls.count) file(s) for "+op.rawValue)
            let importSession=UUID(),importDate=Date()
            var added=0
            do {
                for url in urls {
                    try Task.checkCancellation()
                    status="Inspecting "+url.lastPathComponent+" for "+op.rawValue+"…"
                    let inputLimit=saveInputLimit
                    let staging=try makeSaveIOStaging()
                    defer{try? FileManager.default.removeItem(at:staging)}
                    let work=Task.detached(priority:.utility){
                        let snapshot:URL
                        do {snapshot=try SaveImportSnapshot.copy(url,into:staging)}
                        catch is CancellationError {throw CancellationError()}
                        catch {throw WorkerError.invalid("Could not copy selected file: "+error.localizedDescription)}
                        do {return try SaveOwner.importToDisk(snapshot,operation:op,limit:inputLimit,staging:staging)}
                        catch is CancellationError {throw CancellationError()}
                        catch {throw WorkerError.invalid("Could not validate selected save: "+error.localizedDescription)}
                    }
                    let entries=try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                    for entry in entries {
                        try Task.checkCancellation()
                        let name=entry.name
                        guard !name.isEmpty,name != ".",name != "..",!name.contains("/"),!name.contains("\\"),name.utf8.count<=255 else{throw WorkerError.invalid("Invalid save filename")}
                        let id=UUID(),folder=directory.appendingPathComponent(id.uuidString,isDirectory:true)
                        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
                        let old=items
                        do {
                            let local=folder.appendingPathComponent(name)
                            try FileManager.default.copyItem(at:entry.url,to:local)
                            try FileManager.default.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication],ofItemAtPath:local.path)
                            var item=Item(id:id,filename:name,localPath:"\(id.uuidString)/\(name)",operation:op,account:target)
                            item.importSessionID=importSession;item.importedAt=importDate
                            appendToQueue(item)
                            try persist()
                            added+=1
                        } catch {items=old;try? FileManager.default.removeItem(at:folder);throw error}
                    }
                }
                status="Imported \(added) save(s) for \(op.rawValue). Tap Start / resume queue."
                recordLog("Import",status)
            } catch {
                if added>0 {recordLog("Import","Imported \(added) saves before import stopped.")}
                throw error
            }
        }
    }
    private var saveIOStagingRoot:URL {directory.appendingPathComponent("SaveIOStaging",isDirectory:true)}
    private func makeSaveIOStaging()throws->URL {
        let root=saveIOStagingRoot
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
        let url=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
        return url
    }
    /// Imported decrypted workspaces take the same validated region rewrite
    /// as a completed decrypt result. Never modify the user's selected ZIP.
    func queueImportedRegion(_ url:URL,sourceTitle:String,target:String,region:String,keystone:Data?,regionConfirmed:Bool) {
        guard canManageSaves,AccountID.valid(target),SaveOwner.validTitle(region) else{return}
        let access=url.startAccessingSecurityScopedResource()
        launch(localImport:true) { [self] in
            defer{if access{url.stopAccessingSecurityScopedResource()}}
            let staging=try makeSaveIOStaging()
            defer{try? FileManager.default.removeItem(at:staging)}
            let limit=saveInputLimit
            let converted=staging.appendingPathComponent("converted.zip")
            let work=Task.detached(priority:.utility){
                let snapshot=try SaveImportSnapshot.copy(url,into:staging)
                let size=try snapshot.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
                guard size>0,SaveInputBudget.canBuffer(size,ceiling:limit) else{throw WorkerError.invalid("Not enough available device memory for ReRegion.")}
                let original=try Data(contentsOf:snapshot,options:.mappedIfSafe)
                let info=try SaveOwner.regionSample(original)
                guard info.titleID==sourceTitle,GameTitles.regionMatch(region,source:info.titleID).allowsConversion(confirmed:regionConfirmed) else {
                    throw WorkerError.invalid("Choose a different regional title ID and verify any catalogue warning.")
                }
                let bytes=try SaveOwner.prepareRegion(original,target:region,keystone:keystone,limit:limit)
                try bytes.write(to:converted,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
            }
            try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
            try Task.checkCancellation()
            let id=UUID(),folder=directory.appendingPathComponent(id.uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
            let old=items
            do {
                let local=folder.appendingPathComponent("workspace.zip")
                try FileManager.default.copyItem(at:converted,to:local)
                try FileManager.default.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication],ofItemAtPath:local.path)
                let label=SaveGameGrouping.regionLabel(url.lastPathComponent,source:sourceTitle,target:region)
                var item=Item(id:id,filename:label,localPath:"\(id.uuidString)/workspace.zip",operation:.encrypt,account:target)
                item.targetTitleID=region
                item.importSessionID=UUID();item.importedAt=Date()
                appendToQueue(item)
                try persist()
                status="Queued 1 encrypt job(s). Tap Start / resume queue."
            } catch {items=old;try? FileManager.default.removeItem(at:folder);throw error}
        }
    }
    func queueHandoff(_ ids:[UUID], operation next:GarlicCore.Operation, target:String, region:String? = nil, keystone:Data? = nil,regionConfirmed:Bool=false) {
        guard !busy,queueAvailable else { return }
        launch { [self] in
            guard !ids.isEmpty, (next == .decrypt ? target.isEmpty : AccountID.valid(target)) else { throw WorkerError.invalid("Choose a valid target account and at least one result.") }
            guard next == .encrypt || next == .resign || next == .decrypt else { throw WorkerError.invalid("Unsupported result operation.") }
            guard next != .decrypt || (region == nil && keystone == nil) else {throw WorkerError.invalid("Unsupported result operation.")}
            var added = 0
            for id in Array(Set(ids)).sorted(by:{$0.uuidString < $1.uuidString}) {
                try Task.checkCancellation()
                let source=items.first(where:{$0.id==id && $0.phase=="done" && (next == .encrypt ? $0.operation == .decrypt : ($0.operation == .encrypt || $0.operation == .resign))})
                let original=next == .resign ? downloadedFiles.first(where:{$0.id==id}) : nil
                guard let url=original.map({downloadedURL($0)}) ?? source.flatMap({resultURL($0)}) else{throw WorkerError.invalid("Selected result is unavailable or incompatible.")}
                var filename=original.map{"\($0.gameName) / \($0.name)"} ?? source?.filename ?? ""
                status = "Preparing \(filename) for \(next.rawValue)"
                // Read the live editable copy, not the private original ZIP.
                let inputLimit=saveInputLimit
                let staging=try makeSaveIOStaging()
                defer{try? FileManager.default.removeItem(at:staging)}
                let prepared:(name:String,url:URL)
                if next == .encrypt {
                    let workspace=try await publicLibrary.workspaceURL(id)
                    let staged=staging.appendingPathComponent("workspace.zip")
                    let work=Task.detached(priority:.utility){try SaveWorkspace.archive(workspace,to:staged,limit:inputLimit)}
                    try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                    if let region {
                        // The experimental metadata rewrite still uses the
                        // existing guarded in-memory path.
                        let converted=staging.appendingPathComponent("converted.zip")
                        let rewrite=Task.detached(priority:.utility){
                            let size=try staged.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
                            guard SaveInputBudget.canBuffer(size,ceiling:inputLimit) else{throw WorkerError.invalid("Not enough available device memory for ReRegion.")}
                            let original=try Data(contentsOf:staged,options:.mappedIfSafe)
                            let sourceTitle=try SaveOwner.regionSample(original).titleID
                            let match=GameTitles.regionMatch(region,source:sourceTitle)
                            guard match.allowsConversion(confirmed:regionConfirmed) else {
                                throw WorkerError.invalid("Choose a different regional title ID and verify any catalogue warning.")
                            }
                            let bytes=try SaveOwner.prepareRegion(original,target:region,keystone:keystone,limit:inputLimit)
                            try bytes.write(to:converted,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
                            return sourceTitle
                        }
                        let sourceTitle=try await withTaskCancellationHandler(operation:{try await rewrite.value},onCancel:{rewrite.cancel()})
                        filename=SaveGameGrouping.regionLabel(filename,source:sourceTitle,target:region)
                        prepared=("workspace.zip",converted)
                    } else {prepared=("workspace.zip",staged)}
                } else if let original {
                    let size=try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
                    let header=try DiskSaveIO.prefix(url,count:SaveOwner.ps5EncryptedImageHeaderSize)
                    guard size>4096,size<=inputLimit,UInt64(size)==original.size,
                          BatchDecryptPolicy.safeName(original.name),SaveOwner.isPS5EncryptedImageHeader(header) else{throw WorkerError.invalid("Invalid or oversized original PS5 image.")}
                    prepared=(original.name,url)
                } else {
                    let work=Task.detached(priority:.utility){try SaveOwner.extractEncryptedResult(at:url,to:staging,limit:inputLimit)}
                    prepared=try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                }
                try Task.checkCancellation()
                if items.contains(where:{
                    $0.sourceResultID==id && $0.operation==next && $0.account==target && $0.targetTitleID==(region ?? (next != .encrypt ? source?.targetTitleID : nil)) && QueueRecovery.blocksExplicitResultHandoff(phase:$0.phase) &&
                    FileManager.default.contentsEqual(atPath:directory.appendingPathComponent($0.localPath).path,andPath:prepared.url.path)
                }) {continue}
                let newID=UUID(), folder=directory.appendingPathComponent(newID.uuidString,isDirectory:true)
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
                let local=folder.appendingPathComponent(prepared.name)
                do {
                    try FileManager.default.copyItem(at:prepared.url,to:local)
                    if let original {
                        let work=Task.detached(priority:.utility){
                            try DiskSaveIO.verifyDownloadedCopy(local,size:original.size,sha256:original.sha256)
                        }
                        _=try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                        try Task.checkCancellation()
                    }
                    try FileManager.default.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication],ofItemAtPath:local.path)
                    var item=Item(id:newID,filename:filename,localPath:"\(newID.uuidString)/\(prepared.name)",operation:next,account:target)
                    item.sourceResultID=id
                    item.targetTitleID=region ?? (next != .encrypt ? source?.targetTitleID : nil)
                    appendToQueue(item)
                    do { try persist() } catch { items.removeLast(); throw error }
                    added += 1
                } catch { try? FileManager.default.removeItem(at:folder); throw error }
            }
            status = added == 0 ? "Matching jobs already exist. Resume the queue if needed." : "Queued \(added) \(next.rawValue) job(s). Tap Start / resume queue."
        }
    }
    @Published private(set) var workspaceExport:URL?
    @Published private(set) var workspaceStatus=""
    @Published private(set) var exportingWorkspace=false
    var workspaceGroups:[String] {
        Array(Set(items.filter{$0.phase=="done" && $0.operation == .decrypt}.compactMap{decryptedGroup($0)})).sorted()
    }
    private func createWorkspaceExport(_ url:URL)async throws {
        let access=url.startAccessingSecurityScopedResource()
        defer{if access {url.stopAccessingSecurityScopedResource()}}
        let staging=try makeSaveIOStaging()
        defer{try? FileManager.default.removeItem(at:staging)}
        let staged=staging.appendingPathComponent("workspace-export.zip")
        let work=Task.detached(priority:.utility){try SaveWorkspace.archive(url,to:staged,limit:WorkerClient.maxRemoteInput,single:false)}
        try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
        try Task.checkCancellation()
        let target=try await publicLibrary.writeWorkspaceExport(staged,name:url.lastPathComponent)
        workspaceExport=target
        workspaceStatus=DeviceCopy.text("ZIP saved in Files → GarlicTransfer → Exports → ")+target.lastPathComponent
        status=workspaceStatus
    }
    private func exportWorkspace(resolve:@escaping @MainActor () async throws ->URL) {
        guard !busy,!publishingFiles else{return}
        workspaceExport=nil;workspaceStatus="Creating save ZIP…";exportingWorkspace=true
        launch { [self] in
            defer{exportingWorkspace=false}
            do {
                let url=try await resolve()
                try await createWorkspaceExport(url)
            } catch {
                workspaceStatus=error is CancellationError ? "Save export cancelled." : "Save export failed: "+error.localizedDescription
                throw error
            }
        }
    }
    func exportDatedWorkspaces(_ ids:[UUID],name:String) {
        guard !busy,!publishingFiles,!ids.isEmpty else{return}
        workspaceExport=nil;workspaceStatus="Creating save ZIP…";exportingWorkspace=true
        launch { [self] in
            defer{exportingWorkspace=false}
            do {
                let staging=try makeSaveIOStaging()
                defer{try? FileManager.default.removeItem(at:staging)}
                var workspaces:[(id:UUID,url:URL)]=[]
                for id in ids {
                    guard items.contains(where:{$0.id==id && $0.phase=="done" && $0.operation == .decrypt}) else{throw WorkerError.invalid("Selected result unavailable.")}
                    workspaces.append((id,try await publicLibrary.workspaceURL(id)))
                }
                let selected=workspaces,staged=staging.appendingPathComponent("workspace-export.zip")
                let work=Task.detached(priority:.utility){try SaveWorkspace.archiveSelected(selected,to:staged,limit:WorkerClient.maxRemoteInput)}
                try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                try Task.checkCancellation()
                let target=try await publicLibrary.writeWorkspaceExport(staged,name:name)
                workspaceExport=target
                workspaceStatus=DeviceCopy.text("ZIP saved in Files → GarlicTransfer → Exports → ")+target.lastPathComponent
                status=workspaceStatus
            } catch {
                workspaceStatus=error is CancellationError ? "Save export cancelled." : "Save export failed: "+error.localizedDescription
                throw error
            }
        }
    }
    func exportGameWorkspace(_ group:String) {
        let ids=items.filter{$0.phase=="done" && $0.operation == .decrypt && decryptedGroup($0)==group}.map(\.id)
        exportWorkspace { [self] in
            try await publicLibrary.gameWorkspace(ids:ids)
        }
    }
    func workspacePickerError(_ error:Error) {
        workspaceStatus=error.localizedDescription
    }
    func importWorkspace(_ url:URL,export:Bool=false,target:String="") {
        if export {exportWorkspace {url};return}
        importWorkspaceFolders([url],target:target)
    }
    private func importWorkspaceFolders(_ urls:[URL],target:String) {
        guard folderImportEnabled else{status="Experimental folder import is disabled.";return}
        guard !busy,queueAvailable,!urls.isEmpty else{status="Cannot import saves while work is active or the queue is unavailable.";return}
        guard AccountID.valid(target) else{status="Choose a saved account or enter a valid 16-character hexadecimal Account ID.";return}
        operation = .encrypt
        status="Preparing selected saves…"
        let scoped=urls.filter{$0.startAccessingSecurityScopedResource()}
        launch(localImport:true) { [self] in
            defer{scoped.forEach{$0.stopAccessingSecurityScopedResource()}}
            let importSession=UUID(),importDate=Date()
            var count=0
            for url in urls {
                try Task.checkCancellation()
                let roots=try await Task.detached(priority:.utility){
                    try SaveWorkspace.roots(url)
                }.value
                for root in roots {
                try Task.checkCancellation()
                let inputLimit=saveInputLimit
                let id=UUID(),folder=directory.appendingPathComponent(id.uuidString,isDirectory:true)
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
                let local=folder.appendingPathComponent("workspace.zip")
                do {
                    let work=Task.detached(priority:.utility){try SaveWorkspace.archive(root,to:local,limit:inputLimit)}
                    try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                    try Task.checkCancellation()
                    try FileManager.default.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication],ofItemAtPath:local.path)
                    let old=items
                    var item=Item(id:id,filename:root.lastPathComponent,localPath:"\(id.uuidString)/workspace.zip",operation:.encrypt,account:target)
                    item.importSessionID=importSession;item.importedAt=importDate
                    appendToQueue(item)
                    do{try persist()}catch{items=old;throw error}
                    count+=1
                } catch {try? FileManager.default.removeItem(at:folder);throw error}
                }
            }
            status="Queued \(count) save slot(s). Tap Start / resume queue."
            recordLog("Import",status)
        }
    }
    private func waitForSubmissionWindow() async throws {
        let seconds=submissionRetryDate.timeIntervalSinceNow
        guard seconds>0 else{return}
        // Longer server cooldowns remain recorded; don't keep an app task
        // alive indefinitely or retry before the server's requested time.
        guard seconds<=RetryPolicy.maxActiveWait else{throw WorkerError.invalid("GarlicSaves rate limit, resume after the server cooldown.")}
        status="GarlicSaves rate limit, waiting \(Int(seconds.rounded(.up))) seconds…"
        try await Task.sleep(for:.seconds(seconds))
        try Task.checkCancellation()
    }
    private func batchDecryptIDs(_ item:Item)->[UUID] {
        guard usesOfficialLoadPolicy,item.operation == .decrypt else{return [item.id]}
        let originals=Dictionary(downloadedFiles.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        let candidates=pendingQueue(.decrypt).compactMap { entry -> BatchDecryptPolicy.Input? in
            guard entry.phase=="pending",entry.job==nil,entry.remoteBatchID==nil,
                  let source=entry.sourceResultID,let original=originals[source],
                  let size=try? directory.appendingPathComponent(entry.localPath).resourceValues(forKeys:[.fileSizeKey]).fileSize,
                  size==Int(exactly:original.size) else{return nil}
            // One download manifest belongs to one console game/user.
            // Do not merge different download sessions even if their names match.
            let batch=downloadedURL(original).deletingLastPathComponent().lastPathComponent
            let group=batch+"|"+original.title+"|"+original.owner
            return .init(id:entry.id,group:group,name:original.name,size:size)
        }
        return BatchDecryptPolicy.select(candidates,starting:item.id)
    }
    private func resignBatchCandidates()->[BatchDecryptPolicy.Input] {
        guard usesOfficialLoadPolicy else{return []}
        return pendingQueue(.resign).compactMap { entry -> BatchDecryptPolicy.Input? in
            guard entry.phase=="pending",entry.job==nil,entry.remoteBatchID==nil,
                  AccountID.valid(entry.account) else{return nil}
            let url=directory.appendingPathComponent(entry.localPath)
            guard let size=try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize,
                  let header=try? DiskSaveIO.prefix(url,count:SaveOwner.ps5EncryptedImageHeaderSize),SaveOwner.isPS5EncryptedImageHeader(header) else{return nil}
            return .init(id:entry.id,group:entry.account.lowercased(),name:url.lastPathComponent,size:size)
        }
    }
    private func batchResignIDs(_ item:Item)->[UUID] {
        guard item.operation == .resign else{return [item.id]}
        return BatchDecryptPolicy.select(resignBatchCandidates(),starting:item.id)
    }
    struct QueueDisplayGroup:Identifiable {
        let leader:Item
        let members:[Item]
        var id:UUID {leader.id}
    }
    func imageBatchDisplayGroups(_ entries:[Item])->[QueueDisplayGroup] {
        QueueBatchDisplay.groups(entries,batchID:\.remoteBatchID,completedAt:\.completedAt).map {members in
            let leader=members.first(where:{$0.id==$0.remoteBatchID}) ?? members[0]
            return .init(leader:leader,members:members)
        }
    }
    func queueDisplayGroups(_ op:GarlicCore.Operation)->[QueueDisplayGroup] {
        if op != .decrypt {
            return imageBatchDisplayGroups(currentBatch(op)).filter {$0.members.contains(where:{$0.phase != "done"})}
        }
        return visibleQueueJobs(op).map{.init(leader:$0,members:remoteBatchMembers($0))}
    }
    private func submitQueueItem(_ id:UUID,key:String)async throws->Job {
        guard let i=items.firstIndex(where:{$0.id==id}) else{throw WorkerError.invalid("Queue item unavailable.")}
        if let job=items[i].job {return job}
        guard items[i].phase=="pending" else{throw WorkerError.ambiguousSubmission}
        try await waitForSubmissionWindow()
        try await requireRemoteAuthorization(key:key)
        let item=items[i]
        var ids=Set(item.operation == .resign ? batchResignIDs(item) : batchDecryptIDs(item))
        var file=directory.appendingPathComponent(item.localPath)
        var bundle:URL?
        var encryptStaging:URL?
        var encryptImages:[UUID:SaveWorkspace.EncryptionBatchImage]=[:]
        defer {
            if let bundle {try? FileManager.default.removeItem(at:bundle)}
            if let encryptStaging {try? FileManager.default.removeItem(at:encryptStaging)}
        }
        if item.operation == .encrypt && EncryptionQueueGrouping.eligible(officialHosted:usesOfficialLoadPolicy,
            account:item.account,hasTitleOverride:item.targetTitleID != nil,retryIndividually:item.retryEncryptIndividually == true) {
            let peers=pendingQueue(.encrypt).filter{
                $0.id != id && $0.phase=="pending" && $0.job==nil && $0.remoteBatchID==nil &&
                $0.retryEncryptIndividually != true && $0.targetTitleID==nil && $0.account.lowercased()==item.account.lowercased()
            }
            if !peers.isEmpty {
                let folder=try makeSaveIOStaging()
                encryptStaging=folder
                let staged=folder.appendingPathComponent("encrypt-batch.zip")
                let candidates=([item]+Array(peers.prefix(EncryptionQueueGrouping.maxCount-1))).map{(id:$0.id,url:directory.appendingPathComponent($0.localPath))}
                let limit=saveInputLimit
                let work=Task.detached(priority:.utility){try SaveWorkspace.prepareEncryptionBatch(candidates,in:folder,to:staged,limit:limit)}
                encryptImages=try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                if encryptImages.count>1 {
                    ids=Set(encryptImages.keys);file=staged
                }
            }
        }
        let members=items.filter{ids.contains($0.id)}
        if members.count>1 && item.operation != .encrypt {
            let staged=file.deletingLastPathComponent().appendingPathComponent("batch-"+UUID().uuidString+".zip")
            let entries=members.map {member in
                let url=directory.appendingPathComponent(member.localPath)
                return (name:url.lastPathComponent,url:url)
            }
            // A stored ZIP preserves each original image name. The public API
            // extracts it before the PS5 worker receives the images.
            let work=Task.detached(priority:.utility){try DiskSaveIO.storedZIP(entries,to:staged,limit:BatchDecryptPolicy.maxBytes)}
            try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
            bundle=staged;file=staged
        }
        let size=try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard size>0,size<=saveInputLimit else{throw WorkerError.invalid("Input exceeds the selected worker size limit.")}
        try Task.checkCancellation()
        try await requireRemoteAuthorization(key:key)
        if usesOfficialLoadPolicy {
            await refreshFreeQueue()
            try Task.checkCancellation()
            if freeQueueFull {throw WorkerError.invalid(freeQueueBlockMessage)}
        }
        // Commit ALL members before the POST. A lost response cannot cause
        // the remaining members to be silently submitted again.
        var staged=items
        for index in staged.indices where ids.contains(staged[index].id) {
            staged[index].phase="submitting"
            staged[index].remoteBatchID=members.count>1 ? id : nil
            staged[index].remoteEncryptImage=encryptImages[staged[index].id]
        }
        try persist(staged)
        items=staged
        reportQueueItem(id,members.count>1 ? "Submitting batch of \(members.count) saves…" : "Submitting…")
        func resetSubmission()throws {
            items=try QueueSubmissionCheckpoint.reset(items,ids:ids,clearBatch:{
                $0.remoteBatchID=nil;$0.remoteEncryptImage=nil
            },write:{try persist($0)})
        }
        let job:Job
        do {
            job=try await api.submit(operation:item.operation,account:item.account,file:file,key:key,report:{[weak self] message in
                await self?.reportQueueItem(id,message)
            })
        } catch let error as WorkerSubmissionRateLimit {
            submissionRetryDate=Date().addingTimeInterval(error.retryAfter)
            try resetSubmission()
            reportQueueItem(id,"Waiting for rate limit")
            throw error
        } catch let error as WorkerError {
            if case .http(let code,_) = error,[400,401,403,413,415,422].contains(code) {
                try resetSubmission()
            } else if case .invalid = error {
                try resetSubmission()
            }
            throw error
        }
        let accepted=QueueSubmissionCheckpoint.Acceptance(ids:ids,job:job)
        do {
            try QueueSubmissionCheckpoint.record(accepted,items:items,publish:{items=$0},write:{try persist($0)},writeReceipt:{
                try JSONEncoder().encode($0).write(to:acceptanceReceipt,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
            })
        } catch {
            acceptanceNeedsCheckpoint=true
            throw error
        }
        reportQueueItem(id,"Accepted · checking queue position…")
        recordLog("Queue","Accepted one \(item.operation.rawValue) job for \(members.count) saves.")
        return job
    }
    private func completeQueueFile(_ id:UUID,staged:URL,op:GarlicCore.Operation,total:Int)async throws {
        try Task.checkCancellation()
        guard let item=items.first(where:{$0.id==id}),item.job != nil else{throw WorkerError.invalid("Accepted job unavailable.")}
        if item.remoteBatchID==id {
            if item.operation == .resign || item.operation == .encrypt {try await completeImageBatch(item,staged:staged,total:total)}
            else {try await completeDecryptBatch(item,staged:staged,total:total)}
            return
        }
        let folder=try makeSaveIOStaging()
        defer{try? FileManager.default.removeItem(at:folder)}
        try await commitSingleQueueResult(item,staged:staged,validationFolder:folder,op:op,total:total)
    }
    private func commitSingleQueueResult(_ item:Item,staged:URL,validationFolder:URL,op:GarlicCore.Operation,total:Int)async throws {
        let expectedTitle=downloadedFiles.first(where:{$0.id==item.sourceResultID})?.title ?? (item.operation == .decrypt ? item.targetTitleID : nil)
        let operation=item.operation
        let work=Task.detached(priority:.utility){
            try SaveOwner.validateSingleResult(at:staged,operation:operation,staging:validationFolder,expectedTitle:expectedTitle)
        }
        let owner=try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
        try Task.checkCancellation()
        let file=QueueResultCommit.ResultFile(id:item.id,source:staged,operation:operation)
        try commitQueueResults([file],owners:owner.map{[item.id:$0]} ?? [:])
        await reportCompletedResults([item.id],op:op,total:total)
    }
    private func completeImageBatch(_ leader:Item,staged:URL,total:Int)async throws {
        let members=remoteBatchMembers(leader),op=leader.operation
        guard op == .resign || op == .encrypt,
              members.count>1,members.allSatisfy({$0.operation == op && $0.phase=="known" && $0.account.lowercased()==leader.account.lowercased()}) else{throw WorkerError.invalid("Invalid accepted image batch.")}
        let expected=try members.map { item -> (id:UUID,name:String,size:Int) in
            let name:String,size:Int
            if op == .encrypt {
                guard let image=item.remoteEncryptImage else{throw WorkerError.invalid("Accepted encryption batch metadata unavailable.")}
                name=image.name;size=image.size
            } else {
                let input=directory.appendingPathComponent(item.localPath)
                name=input.lastPathComponent
                size=try input.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
            }
            guard size>4096,BatchDecryptPolicy.safeName(name) else{throw WorkerError.invalid("Batch original unavailable.")}
            return (item.id,name,size)
        }
        let folder=try makeSaveIOStaging()
        let fm=FileManager.default
        defer{try? fm.removeItem(at:folder)}
        let work=Task.detached(priority:.utility){
            let extracted=folder.appendingPathComponent("extracted",isDirectory:true)
            try FileManager.default.createDirectory(at:extracted,withIntermediateDirectories:true)
            try SaveOwner.extractArchive(at:staged,to:extracted)
            let files=try FileManager.default.contentsOfDirectory(at:extracted,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            try BatchDecryptPolicy.validateReturnedNames(expected:expected.map(\.name),actual:files.map(\.lastPathComponent))
            for entry in expected {
                try Task.checkCancellation()
                let file=extracted.appendingPathComponent(entry.name)
                let values=try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                let header=try DiskSaveIO.prefix(file,count:SaveOwner.ps5EncryptedImageHeaderSize)
                guard values.isRegularFile==true,values.isSymbolicLink != true,values.fileSize==entry.size,
                      SaveOwner.isPS5EncryptedImageHeader(header) else{throw WorkerError.invalid("Invalid returned PS5 image. Accepted job retained.")}
                try DiskSaveIO.storedZIP([(name:entry.name,url:file)],to:folder.appendingPathComponent(entry.id.uuidString+".zip"),limit:WorkerClient.maxRemoteInput)
            }
        }
        try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
        try Task.checkCancellation()
        let files=expected.map{QueueResultCommit.ResultFile(id:$0.id,source:folder.appendingPathComponent($0.id.uuidString+".zip"),operation:op)}
        try commitQueueResults(files,owners:[:])
        await reportCompletedResults(Set(members.map(\.id)),op:op,total:total)
        recordLog("Queue","Separated \(members.count) validated images from one \(op.rawValue) job.")
    }
    private func completeDecryptBatch(_ leader:Item,staged:URL,total:Int)async throws {
        let members=remoteBatchMembers(leader)
        guard members.count>1,members.allSatisfy({$0.operation == .decrypt && $0.phase=="known"}) else{throw WorkerError.invalid("Invalid accepted decrypt batch.")}
        let originals=Dictionary(downloadedFiles.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        let expected=try members.map {item -> (id:UUID,name:String,title:String) in
            guard let source=item.sourceResultID,let original=originals[source] else{throw WorkerError.invalid("Batch original unavailable.")}
            return (item.id,original.name,original.title)
        }
        let folder=saveIOStagingRoot.appendingPathComponent("split-"+UUID().uuidString,isDirectory:true)
        let fm=FileManager.default
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        defer{try? fm.removeItem(at:folder)}
        let work=Task.detached(priority:.utility){() throws -> [UUID:String] in
            let extracted=folder.appendingPathComponent("extracted",isDirectory:true)
            try FileManager.default.createDirectory(at:extracted,withIntermediateDirectories:true)
            try SaveOwner.extractArchive(at:staged,to:extracted)
            let roots=try SaveWorkspace.roots(extracted)
            // The worker writes each mounted save into its original basename.
            // Refuse missing, duplicate, extra or nested save roots.
            guard roots.allSatisfy({$0.deletingLastPathComponent().standardizedFileURL.path==extracted.standardizedFileURL.path}) else{throw WorkerError.invalid("Unexpected nested batch result. Accepted job retained.")}
            try BatchDecryptPolicy.validateReturnedNames(expected:expected.map(\.name),actual:roots.map(\.lastPathComponent))
            var owners:[UUID:String]=[:]
            for entry in expected {
                try Task.checkCancellation()
                let root=extracted.appendingPathComponent(entry.name,isDirectory:true)
                let sfo=root.appendingPathComponent("sce_sys/param.sfo")
                let length=try sfo.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
                guard length>0,length<=32768 else{throw WorkerError.invalid("Invalid batch save metadata.")}
                let bytes=try Data(contentsOf:sfo)
                let (_,title)=try SaveOwner.patchRegionSFO(bytes,target:"PPSA00000")
                guard title==entry.title else{throw WorkerError.invalid("Batch save title does not match its original.")}
                let owner=try SaveOwner.fromSFO(bytes)
                let output=folder.appendingPathComponent(entry.id.uuidString+".zip")
                try SaveWorkspace.archive(root,to:output,limit:WorkerClient.maxRemoteInput)
                owners[entry.id]=owner
            }
            return owners
        }
        let owners=try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
        try Task.checkCancellation()
        let files=expected.map{QueueResultCommit.ResultFile(id:$0.id,source:folder.appendingPathComponent($0.id.uuidString+".zip"),operation:.decrypt)}
        try commitQueueResults(files,owners:owners)
        await reportCompletedResults(Set(members.map(\.id)),op:.decrypt,total:total)
        recordLog("Queue","Verified and separated \(members.count) results from one decrypt job.")
    }
    private func commitQueueResults(_ files:[QueueResultCommit.ResultFile],owners:[UUID:String])throws {
        let byID=Dictionary(items.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        let namedFiles=files.map{file in
            QueueResultCommit.ResultFile(id:file.id,source:file.source,operation:file.operation,
                                         regionTitle:byID[file.id]?.targetTitleID,label:byID[file.id]?.filename ?? "")
        }
        try QueueResultCommit.commit(namedFiles,in:directory){paths in
            var next=items
            let completed=Date()
            for index in next.indices {
                let id=next[index].id
                guard let output=paths[id] else{continue}
                next[index].output=output
                next[index].phase="done"
                next[index].completedAt=completed
                next[index].remoteBatchID=nil
                if next[index].operation == .decrypt {
                    next[index].ownerID=owners[id]
                    next[index].ownerError=owners[id]==nil ? "No linked account ID found in the decrypted save." : nil
                    next[index].ownerChecked=true
                }
            }
            try persist(next)
            items=next
        }
    }
    private func reportCompletedResults(_ ids:Set<UUID>,op:GarlicCore.Operation,total:Int)async {
        for id in ids {reportQueueItem(id,"Completed")}
        let done=currentBatch(op).filter{$0.phase=="done"}.count
        workLease.progress(done:done,total:total,subtitle:op.rawValue.capitalized+" queue")
        status="\(op.rawValue.capitalized): \(done) of \(total) completed"
        if UIApplication.shared.isProtectedDataAvailable {
            for item in items.filter({ids.contains($0.id)}) {await publishResult(item)}
        }
    }
    private enum QueueEvent:Sendable {
        case submitted(UUID,Job)
        case finished(UUID,URL)
        case submissionFailed(UUID,Error)
        case finishFailed(UUID,Error)
    }
    private var adaptivePolicy=AdaptiveQueuePolicy(mode:.standard)
    private func noteQueueGateway(_ code:Int) {
        if adaptivePolicy.noteGateway(code) {
            recordLog("Queue","Repeated gateway errors, switching to one outstanding job for this batch.")
            status="Server gateway errors, continuing one job at a time."
        }
    }
    private func pollQueueJob(_ id:UUID,job:Job,key:String)async->QueueEvent {
        do {
            let result=saveIOStagingRoot.appendingPathComponent("result-\(id.uuidString).partial")
            try FileManager.default.createDirectory(at:saveIOStagingRoot,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
            try await api.finishToFile(job:job,key:key,destination:result,onTransientHTTP:{[weak self] code in
                await self?.noteQueueGateway(code)
            },onJobLogs:{[weak self] messages,running in
                await self?.recordHostedJobLogs(messages,for:id,running:running)
            },localLogDetails:true,report:{[weak self] message in
                await self?.reportQueueItem(id,message)
            })
            return .finished(id,result)
        } catch {return .finishFailed(id,error)}
    }
    private func runLocalQueue(_ op:GarlicCore.Operation)async throws {
        guard queueAvailable else{throw WorkerError.invalid("Queue unavailable.")}
        let session=try sessionForLocal()
        let batch=currentBatch(op)
        guard !batch.contains(where:{$0.phase != "done" && ($0.job != nil || !["pending","local-interrupted"].contains($0.phase))}) else {
            throw WorkerError.invalid("Resolve remote jobs before processing locally.")
        }
        runningOperation=op;queueMessages=[:]
        defer{runningOperation=nil;queueMessages=[:]}
        try prepareWorkingFiles(batch)
        let total=batch.count
        if batch.contains(where:{$0.phase != "done"}) {
            status="Checking local helper…"
            let started=Date()
            do {
                try await session.prepare()
                recordLog("Local worker","Compatible local helper verified before processing.")
            } catch is CancellationError {throw CancellationError()}
            catch {
                let detail=PrivacyText.redact(error.localizedDescription)
                recordLog("Local worker","Helper readiness check failed before sending a save. Queue and original files kept.")
                TesterDiagnosticsStore.shared.capture("Local helper startup",rows:[.init(title:"Helper startup",state:"Fail",detail:detail)],started:started)
                throw WorkerError.invalid("Local helper is not ready. Check the JB PS5 or use Start local helper, then resume: "+error.localizedDescription)
            }
        }
        for item in batch where item.phase != "done" {
            try Task.checkCancellation()
            guard let i=items.firstIndex(where:{$0.id==item.id}) else{throw WorkerError.invalid("Missing queue item.")}
            let previous=items[i]
            items[i].phase="local-interrupted"
            do{try persist()}catch{items[i]=previous;throw error}
            reportQueueItem(item.id,"Processing on local PS5…")
            let file=directory.appendingPathComponent(item.localPath)
            let started=Date()
            do{
                var reuseOriginal:URL?
                if op == .encrypt && UserDefaults.standard.bool(forKey:"localJBReuseOriginalCow") {
                    guard item.targetTitleID==nil,let sourceID=item.sourceResultID,
                          let source=items.first(where:{$0.id==sourceID && $0.operation == .decrypt && $0.phase=="done"}) else {
                        throw WorkerError.invalid("Original CoW reuse requires Encrypt queued from a completed decrypt with its original encrypted input retained.")
                    }
                    reuseOriginal=directory.appendingPathComponent(source.localPath)
                    recordLog("Local worker","Experimental original CoW reuse selected. Original image retained; existing game files may grow or shrink within available capacity.")
                }
                let staging=try makeSaveIOStaging()
                defer{try? FileManager.default.removeItem(at:staging)}
                let result=staging.appendingPathComponent("result.zip")
                _=try await session.process(operation:op,account:item.account,file:file,targetTitle:item.targetTitleID,destination:result,reuseOriginal:reuseOriginal,report:{[weak self] message in
                    Task{@MainActor in self?.recordLog("Local worker",message)}
                })
                try await commitSingleQueueResult(item,staged:result,validationFolder:staging,op:op,total:total)
                TesterDiagnosticsStore.shared.capture("Local save processing",rows:[.init(title:op.rawValue.capitalized,state:"Pass",detail:"Worker result passed local validation and was saved. In-game validity is not tested.")],started:started)
            }catch{
                let detail=PrivacyText.redact(error.localizedDescription)
                TesterDiagnosticsStore.shared.capture("Local save processing",rows:[.init(title:op.rawValue.capitalized,state:error is CancellationError ? "Not tested" : "Fail",detail:detail)],started:started)
                if detail.contains("Cannot finalize the populated CoW image"){
                    recordLog("Local worker","Native PS5 CoW finalization failed. Output was withheld; original input retained. Console-side /data/garlic/log.txt may include the native conversion result and errno.")
                }
                throw error
            }
        }
        status="Ready"
        recordLog("Queue","Local "+op.rawValue+" batch completed.")
    }
    func runQueue(_ requested:GarlicCore.Operation? = nil) {
        checkpointRevokedJobsIfIdle()
        guard !revocationCleanupPending || useLocalWorker else{return}
        let op=requested ?? operation
        launch(usesLocalHelper:useLocalWorker) { [self] in
            if useLocalWorker {try await runLocalQueue(op);return}
            guard !currentBatch(op).contains(where:{$0.phase=="local-interrupted"}) else{throw WorkerError.invalid("Resume or remove the interrupted local job using the local backend.")}
            guard queueAvailable,let key=credentials?.worker_key else{throw WorkerError.invalid("Authorize GarlicSaves first")}
            try flushAcceptedJobCheckpoint()
            runningOperation=op
            queueMessages=[:]
            defer{runningOperation=nil;queueMessages=[:];try? FileManager.default.removeItem(at:saveIOStagingRoot)}
            // Check current authorization before starting remote work. Network
            // failure alone does not revoke a previously usable credential.
            try await requireRemoteAuthorization(key:key,refresh:true)
            await refreshProcessingLoad()
            if usesOfficialLoadPolicy {await refreshFreeQueue(force:true)}
            try Task.checkCancellation()
            // The adaptive error fallback is independent of temporary load
            // restrictions, which may lift during a running batch.
            adaptivePolicy=AdaptiveQueuePolicy(mode:.fast)
            let batch=currentBatch(op)
            try prepareWorkingFiles(batch)
            let total=batch.count
            // Unconfirmed submissions must not prevent recovery of known IDs.
            // Hold new POSTs until the user resolves the uncertain entry.
            let initialLimit=min(adaptivePolicy.limit,processingMode.jobLimit)
            status="\(op.rawValue.capitalized): up to \(initialLimit) concurrent server jobs…"
            recordLog("Queue","Starting rolling \(op.rawValue) queue with up to \(initialLimit) outstanding jobs.")
            workLease.progress(done:batch.filter{$0.phase=="done"}.count,total:total,subtitle:"\(op.rawValue.capitalized) queue")
            try await withThrowingTaskGroup(of:QueueEvent.self) {group in
                var active=Set<UUID>()
                var submitting:UUID?
                var terminalError:Error?
                while true {
                    try Task.checkCancellation()
                    // Recheck entitlement at queue boundaries on every remote
                    // backend. Accepted work is never cancelled on downgrade.
                    if terminalError==nil {
                        let wasLocked=fastProcessingLocked
                        if accountStatusChecked.map({Date().timeIntervalSince($0)>=300}) ?? true {
                            await refreshAccountStatus()
                        }
                        await refreshProcessingLoad()
                        if usesOfficialLoadPolicy {await refreshFreeQueue()}
                        try Task.checkCancellation()
                        if wasLocked != fastProcessingLocked {
                            recordLog("Queue",fastProcessingLocked ? "Fast access no longer verified. Continuing in Standard mode." : "Fast access verified. Preferred processing mode restored.")
                        }
                    }
                    // Refill each available slot, without waiting for its peer.
                    // Existing job IDs always take precedence over new POSTs.
                    if accountStatusRejected {terminalError=terminalError ?? WorkerError.invalid(GarlicSavesAuthorizationState.reauthorizeMessage)}
                    while terminalError==nil {
                        let pending=visibleQueueJobs(op)
                        let known=pending.filter{$0.job != nil && $0.phase != "failed"}
                        let blocked=pending.contains{QueueRecovery.blocksNewSubmissions(phase:$0.phase,hasJob:$0.job != nil) && $0.id != submitting}
                        guard let id=QueueWindow.next(known:known.map(\.id),pending:pending.filter{$0.phase=="pending" && $0.job==nil}.map(\.id),active:active,submitting:submitting,limit:min(adaptivePolicy.limit,processingMode.jobLimit),allowNew:!blocked && !(usesOfficialLoadPolicy && freeQueueFull)) else{break}
                        if let job=known.first(where:{$0.id==id})?.job {
                            active.insert(id)
                            group.addTask {[self] in await pollQueueJob(id,job:job,key:key)}
                        } else {
                            submitting=id
                            group.addTask {[self] in
                                do {return .submitted(id,try await submitQueueItem(id,key:key))}
                                catch {return .submissionFailed(id,error)}
                            }
                        }
                    }
                    if active.isEmpty && submitting==nil {
                        if let terminalError {throw terminalError}
                        let remaining=pendingQueue(op)
                        if remaining.contains(where:{QueueRecovery.isUnconfirmed(phase:$0.phase,hasJob:$0.job != nil)}) {
                            throw WorkerError.invalid("Accepted jobs recovered. Check GarlicSaves before removing the unconfirmed submission.")
                        }
                        if usesOfficialLoadPolicy && freeQueueFull && remaining.contains(where:{$0.phase=="pending" && $0.job==nil}) {
                            throw WorkerError.invalid(freeQueueBlockMessage)
                        }
                        guard remaining.isEmpty else{throw WorkerError.invalid("Queue contains an unresolved job. Check the dashboard.")}
                        break
                    }
                    guard let event=try await group.next() else{throw WorkerError.invalid("Queue stopped before all accepted jobs completed.")}
                    try Task.checkCancellation()
                    switch event {
                    case .submitted(let id,let job):
                        submitting=nil
                        active.insert(id)
                        group.addTask {[self] in await pollQueueJob(id,job:job,key:key)}
                    case .finished(let id,let result):
                        try await completeQueueFile(id,staged:result,op:op,total:total)
                        active.remove(id)
                    case .submissionFailed(let id,let error):
                        submitting=nil
                        await noteRemoteAuthorizationFailure(error)
                        if usesOfficialLoadPolicy {await refreshFreeQueue(force:true)}
                        if let throttled=error as? WorkerSubmissionRateLimit {
                            let retry=adaptivePolicy.noteRateLimit()
                            recordLog("Queue","Server rate limit, switching to one job for this batch.")
                            if !retry {terminalError=terminalError ?? throttled}
                        } else {
                            // A POST with an unknown outcome must never be repeated.
                            terminalError=terminalError ?? error
                            reportQueueItem(id,"Submission stopped")
                        }
                    case .finishFailed(let id,let error):
                        active.remove(id)
                        await noteRemoteAuthorizationFailure(error)
                        terminalError=terminalError ?? error
                        if let failure=error as? WorkerJobFailed,let item=items.first(where:{$0.id==id}) {
                            let ids=queueRemovalGroup(item)
                            let previous=items
                            for index in items.indices where ids.contains(items[index].id) && items[index].phase != "done" {
                                items[index].phase="failed"
                            }
                            do {try persist()} catch {items=previous;throw error}
                            reportQueueItem(id,"Failed")
                            if item.operation == .encrypt && ids.count>1 {
                                recordLog("Queue","The server confirmed that the encryption batch failed. Retry individually to requeue these saves.")
                            }
                            recordLog("Queue","Worker confirmed job failure: "+failure.localizedDescription)
                        } else if case WorkerError.http(404,_) = error,let item=items.first(where:{$0.id==id}) {
                            let ids=queueRemovalGroup(item),previous=items
                            for index in items.indices where ids.contains(items[index].id) && items[index].phase=="known" {
                                items[index].remoteJobUnavailable=true
                            }
                            do {try persist()} catch {items=previous;throw error}
                            reportQueueItem(id,"Job unavailable · review required")
                            terminalError=WorkerError.invalid("An accepted job is unavailable. Check the GarlicSaves dashboard before requeuing.")
                        } else {
                            reportQueueItem(id,"Paused, accepted job retained")
                        }
                    }
                    // On terminal failure, drain other already-started work,
                    // then surface the error. Never start another submission.
                }
            }
            try Task.checkCancellation()
            recordLog("Queue","\(op.rawValue.capitalized) batch completed, \(total) results. Results copied to Files where supported.")
            status="Ready"
        }
    }
    private var saveLinks:[SaveDependencyGraph.Link] {
        items.compactMap{item in
            item.sourceResultID.map{SaveDependencyGraph.Link(id:item.id,parent:$0)}
        }
    }
    func linkedSaveIDs(_ id:UUID)->Set<UUID> {
        SaveDependencyGraph.descendants(of:id,links:saveLinks)
    }
    var deletableSaveIDs:Set<UUID> {
        let unresolved=Set(items.filter{$0.remoteBatchID != nil && $0.phase != "done"}.compactMap(\.sourceResultID))
        return Set(downloadedFiles.map(\.id)).subtracting(unresolved).union(items.filter{$0.phase=="done" || $0.phase==QueueRecovery.savedInputPhase}.map(\.id))
    }
    var canManageSaves:Bool {!busy && !publishingFiles && queueAvailable}
    func canDeleteSave(_ id:UUID)->Bool {
        canManageSaves && deletableSaveIDs.contains(id)
    }
    func deletionDescription(_ id:UUID,original:Bool)->String {
        deletionDescription([id])
    }
    func deletionDescription(_ ids:Set<UUID>)->String {
        let closure=SaveDependencyGraph.closure(of:ids,links:saveLinks)
        let originals=downloadedFiles.filter{closure.contains($0.id)}
        let related=items.filter{closure.contains($0.id)}
        let linked=closure.subtracting(ids)
        var message=localized("Remove \(originals.count) downloaded original(s) and \(related.count) result(s) or queue entries from GarlicTransfer.")
        if !linked.isEmpty {message+=" "+localized("Includes \(linked.count) additional linked result(s) or jobs.")}
        if related.contains(where:{$0.phase != "done" && ($0.job != nil || $0.phase=="submitting")}) {
            message+=" "+localized("Submitted GarlicSaves jobs are not cancelled on the server.")
        }
        return message+" "+localized("Matching GarlicTransfer Files copies are also deleted. PS5 saves and separate exports are kept. This cannot be undone.")
    }
    func deleteLocalSave(_ id:UUID,original:Bool) {
        Task{await deleteLocalSaves([id])}
    }
    func deleteLocalSaves(_ ids:Set<UUID>) async {
        guard canManageSaves,!ids.isEmpty,ids.isSubset(of:deletableSaveIDs) else{status="Cannot delete while work is active or the selection is no longer available.";return}
        guard UIApplication.shared.isProtectedDataAvailable else{status="Unlock your device before deleting saves.";return}
        busy=true;publishingFiles=true
        defer{busy=false;publishingFiles=false}
        let fm=FileManager.default
        let closure=SaveDependencyGraph.closure(of:ids,links:saveLinks)
        let removed=items.filter{closure.contains($0.id)}
        let originals=downloadedFiles.filter{closure.contains($0.id)}
        let removeIDs=Set(removed.map(\.id))
        do {
            // Validate the entire batch before changing the checkpoint.
            for file in originals {
                let parts=file.relativePath.split(separator:"/")
                guard parts.count==3,parts[0]=="Downloads",UUID(uuidString:String(parts[1])) != nil,parts[2]==Substring(file.id.uuidString) else{throw WorkerError.invalid("Invalid original save path")}
            }
            for item in removed {
                let prefix=item.id.uuidString+"/"
                guard item.localPath.hasPrefix(prefix),
                      item.output.map({$0.hasPrefix(prefix)}) ?? true,
                      !item.localPath.split(separator:"/").contains(".."),
                      !(item.output?.split(separator:"/").contains("..") ?? false) else{throw WorkerError.invalid("Invalid linked save path")}
            }
            // Remove tracked public copies before dropping their private
            // references. If a copy cannot be safely identified or removed,
            // retain the app entries so the user can resolve it and retry.
            for item in removed where item.phase=="done" {
                try await publicLibrary.deleteResult(id:item.id,operation:item.operation.rawValue,label:item.filename,gameGroup:decryptedGroup(item))
            }
            for file in originals {
                let source=downloadedURL(file)
                let batch=source.deletingLastPathComponent().lastPathComponent
                try await publicLibrary.deleteDownload(id:file.id,source:source,filename:file.name,game:file.gameName,titleID:file.title,owner:file.displayOwner,batch:batch)
            }
            let previous=items
            items.removeAll{removeIDs.contains($0.id)}
            do {try persist()} catch {items=previous;throw error}
            lastUploadSelection.subtract(removeIDs)
            var failures=0,deletedOriginals=Set<UUID>()
            for item in removed {
                let folder=directory.appendingPathComponent(item.id.uuidString,isDirectory:true)
                if fm.fileExists(atPath:folder.path) {
                    do {try fm.removeItem(at:folder)} catch {failures+=1}
                }
            }
            for file in originals {
                do {
                    let url=downloadedURL(file)
                    if fm.fileExists(atPath:url.path){try fm.removeItem(at:url)}
                    deletedOriginals.insert(file.id)
                } catch {failures+=1}
            }
            downloadedFiles.removeAll{deletedOriginals.contains($0.id)}
            let count=removed.count+deletedOriginals.count
            status=failures==0 ? "Deleted \(count) local save(s) or queue entries and matching Files copies." : "Removed \(count) local entries and matching Files copies, but \(failures) private file cleanup(s) failed."
            filesStatus=status
        } catch {status="Delete failed: "+error.localizedDescription;filesStatus=status}
        recordLog("Files",status)
    }
    func resultURL(_ item: Item) -> URL? { item.output.map { directory.appendingPathComponent($0) } }
    func inspectOwner(_ id: UUID) {
        guard !busy, let index = items.firstIndex(where: { $0.id == id }), items[index].operation == .decrypt,
            items[index].phase == "done", let url = resultURL(items[index]) else { return }
        launch { [self] in
            let result = await Task.detached(priority:.utility) {
                Self.readOwner(url)
            }.value
            guard let i = items.firstIndex(where: { $0.id == id }) else { return }
            items[i].ownerID = result.0; items[i].ownerError = result.1; items[i].ownerChecked = true
            try persist()
            status = result.0 == nil ? "Account ID unavailable in this decrypted result." : "Account ID found."
        }
    }
    nonisolated private static func readOwner(_ url: URL) -> (String?,String?) {
        do {
            let size = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
            guard size > 0,size <= WorkerClient.maxRemoteInput else { return (nil,"Result exceeds the metadata inspection limit.") }
            let owner = try SaveOwner.fromZIP(at:url)
            return (owner, owner == nil ? "No sce_sys/param.sfo found." : nil)
        } catch { return (nil,error.localizedDescription) }
    }
    func pairConsole() {
        guard canManageConsoles,transferBackendReady,let selected=selectedConsole,let key=transferKey else {return}
        launch(usesLocalHelper:useLocalTransferOracle) { [self] in
            pairing=true
            defer {pairing=false}
            pairingStatus="Opening pairing listener…"
            do {
                try await prepareTransferOracle {message in pairingStatus=message}
                let result=try await NativePairing.pair(console:selected,api:try transferAPI(),key:key) { [weak self] message in
                    await MainActor.run { self?.pairingStatus=message }
                }
                try ConsoleApprovalStore.save(result,host:selected.info.hostID)
                UserDefaults.standard.set(selected.info.hostID.lowercased(),forKey:"lastPS5HostID")
                UserDefaults.standard.set(selected.info.hostID.lowercased(),forKey:"lastPairedPS5HostID")
                nextProbe=Date().addingTimeInterval(15)
                pairingStatus="Console approval saved in Keychain. Pairing capture complete."
                console="\(selected.info.name) · Paired"
                status=pairingStatus
            } catch {
                if !useLocalTransferOracle {await noteRemoteAuthorizationFailure(error)}
                pairingStatus=error is CancellationError ? "Pairing cancelled." : error.localizedDescription
                throw error
            }
        }
    }
    func selectConsole(_ result: LocatedConsole) {
        guard canManageConsoles,let current=discoveredConsoles.first(where:{
            $0.info.hostID.lowercased()==result.info.hostID.lowercased()
        }) else{return}
        let host=current.info.hostID.lowercased()
        forgottenConsoleHosts.remove(host)
        UserDefaults.standard.set(Array(forgottenConsoleHosts).sorted(),forKey:"forgottenPS5Hosts")
        applyConsoleSelection(current)
    }
    func pairDiscoveredConsole(_ result:LocatedConsole) {
        guard canManageConsoles,transferBackendReady else{return}
        selectConsole(result)
        guard isSelectedConsole(result) else{return}
        pairConsole()
    }
    func forgetConsole(_ result:LocatedConsole) {
        guard canManageConsoles else{return}
        let host=result.info.hostID.lowercased()
        guard !ConsoleInfo.isTransferSource(hostID:host,name:result.info.name) else{return}
        do {
            try ConsoleApprovalStore.remove(host)
            forgottenConsoleHosts.insert(host)
            let defaults=UserDefaults.standard
            defaults.set(Array(forgottenConsoleHosts).sorted(),forKey:"forgottenPS5Hosts")
            if defaults.string(forKey:"lastPS5HostID")?.lowercased()==host || isSelectedConsole(result) {
                defaults.removeObject(forKey:"lastPS5HostID")
                defaults.removeObject(forKey:"lastPS5IPv4")
            }
            if defaults.string(forKey:"lastPairedPS5HostID")?.lowercased()==host {
                defaults.removeObject(forKey:"lastPairedPS5HostID")
            }
            if isSelectedConsole(result) {
                selectedConsole=nil
                consoleIP=""
                console="Not connected"
            }
            // Refresh all approval-dependent UI even when forgetting an
            // unselected console; Keychain itself is not observable.
            located=Array(located)
            pairingStatus=DeviceCopy.text("PS5 pairing forgotten on this device.")
            nextProbe=Date().addingTimeInterval(15)
        } catch {pairingStatus=error.localizedDescription}
    }
    private func applyConsoleSelection(_ result: LocatedConsole) {
        guard !ConsoleInfo.isTransferSource(hostID:result.info.hostID,name:result.info.name) else {
            console="That device is a GarlicTransfer source, not a PS5."
            return
        }
        pairedProbeMisses=0
        selectedConsole = result
        consoleIP = result.ip
        console = "\(result.info.name) · \(ConsoleApprovalStore.exists(result.info.hostID) ? "Paired" : "Discovered, not paired")"
        pairingStatus=""
        UserDefaults.standard.set(result.ip, forKey:"lastPS5IPv4")
        UserDefaults.standard.set(result.info.hostID.lowercased(),forKey:"lastPS5HostID")
        if ConsoleApprovalStore.exists(result.info.hostID) {
            UserDefaults.standard.set(result.info.hostID.lowercased(),forKey:"lastPairedPS5HostID")
        }
        nextProbe=Date().addingTimeInterval(15)
    }
    func discover(manual: Bool = false, automatic: Bool = false, fullSearch:Bool=false) {
        guard !automatic || jbConfigurationScopes.isEmpty else{return}
        guard canManageConsoles else { return }
        pairedProbeMisses=0
        let manualIP = manual ? consoleIP.trimmingCharacters(in:.whitespacesAndNewlines) : nil
        let cached = UserDefaults.standard.string(forKey:"lastPS5IPv4") ?? selectedConsole?.ip
        let preferred = preferredHost ?? selectedConsole?.info.hostID.lowercased()
        let previous = selectedConsole
        let fullScan = fullSearch || (automatic && Date().timeIntervalSince(lastFullScan)>=20) || preferred==nil
        let gen=UUID()
        probeGeneration=gen
        pairedProbeTask?.cancel();pairedProbeTask=nil
        automaticDiscovery=automatic
        searching=true
        if !automatic {
            selectedConsole=nil
            if fullScan && !manual {located=[]}
            console=manual ? "Checking PS5 address…" : "Searching local Wi-Fi…"
        } else if previous==nil {
            console="Reconnecting to PS5…"
        }
        discoveryTask=Task {
            defer {
                if probeGeneration==gen {
                    discoveryTask=nil
                    searching=false
                    nextProbe=Date().addingTimeInterval(selectedConsole == nil ? 5 : 15)
                }
            }
            do {
                let (results,complete)=try await scanConsoles(manualIP:manualIP,cached:cached,preferred:preferred,automatic:automatic,fullScan:fullScan)
                try Task.checkCancellation()
                guard probeGeneration==gen else {return}
                if complete {
                    lastFullScan=Date()
                    located=results
                } else {
                    // A single-address probe cannot establish that other
                    // consoles are offline. Preserve the last full scan.
                    let hosts=Set(results.map{$0.info.hostID.lowercased()})
                    let addresses=Set(results.map(\.ip))
                    located=located.filter{!hosts.contains($0.info.hostID.lowercased()) && !addresses.contains($0.ip)}+results
                }
                let eligible=results.filter{!forgottenConsoleHosts.contains($0.info.hostID.lowercased())}
                if let preferred,!manual,!forgottenConsoleHosts.contains(preferred) {
                    let matches=eligible.filter{$0.info.hostID.lowercased()==preferred}
                    if matches.count==1,let match=matches.first {
                        if previous?.ip==match.ip && automatic {
                            selectedConsole=match
                            console="\(match.info.name) · \(ConsoleApprovalStore.exists(match.info.hostID) ? "Paired" : "Discovered, not paired")"
                        } else { applyConsoleSelection(match) }
                    } else {
                        selectedConsole=nil
                        console=results.isEmpty ? "Saved PS5 offline. \(autoReconnect ? "Retrying automatically…" : "Tap Locate PS5 to retry.")" : "Saved PS5 not found. Select a console manually."
                    }
                } else if !manual,eligible.filter({ConsoleApprovalStore.exists($0.info.hostID)}).count==1,
                          let paired=eligible.first(where:{ConsoleApprovalStore.exists($0.info.hostID)}) {
                    applyConsoleSelection(paired)
                } else if eligible.count==1,results.count==1,let result=eligible.first {
                    applyConsoleSelection(result)
                } else if results.isEmpty {
                    selectedConsole=nil
                    console=manual ? "No physical PS5 found at that address. Check the console's network settings." : "No PS5 found. \(autoReconnect ? "Retrying automatically…" : "Check Wi-Fi and try again.")"
                } else {
                    selectedConsole=nil
                    console=results.count==1 ? "Select your PS5." : "\(results.count) consoles found. Select your PS5."
                }
            } catch is CancellationError {
                if !automatic,probeGeneration==gen {console="PS5 discovery cancelled."}
            } catch {
                guard probeGeneration==gen else {return}
                selectedConsole=nil
                console=error.localizedDescription
            }
        }
    }
    private func scanConsoles(manualIP:String?,cached:String?,preferred:String?,automatic:Bool,fullScan:Bool)async throws->([LocatedConsole],Bool) {
        if let manualIP {return (try await LANDiscovery.scanAsync(manualIP:manualIP,cachedIP:nil),false)}
        if !fullScan,let cached {
            let fast=try? await LANDiscovery.scanAsync(manualIP:cached,cachedIP:nil,responseWindow:1.5)
            try Task.checkCancellation()
            if let fast,fast.contains(where:{console in
                if let preferred {return console.info.hostID.lowercased()==preferred}
                return ConsoleApprovalStore.exists(console.info.hostID)
            }) {return (fast,false)}
        }
        // Fall back to a complete search when the saved address fails,
        // periodically, or when the user explicitly requests every console.
        return (try await LANDiscovery.scanAsync(manualIP:nil,cachedIP:cached),true)
    }

}
@main struct GarlicTransferApp: App {
    @StateObject private var model = Model()
    var body: some Scene {
        WindowGroup {
            ContentView(model:model)
                .modifier(IPadTextScaling())
                .preferredColorScheme(model.appearanceMode.preferredScheme)
                .environment(\.locale,model.uiLocale)
        }
    }
}
@MainActor private struct IPadTextScaling: ViewModifier {
    @AppStorage("ipadTextScale") private var offset=0.0
    @Environment(\.dynamicTypeSize) private var systemSize
    private static let sizes:[DynamicTypeSize]=[
        .xSmall,.small,.medium,.large,.xLarge,.xxLarge,.xxxLarge,
        .accessibility1,.accessibility2,.accessibility3,.accessibility4,.accessibility5
    ]
    private var adjustedSize:DynamicTypeSize {
        let base=Self.sizes.firstIndex(of:systemSize) ?? 3
        let step=Int(max(-2,min(3,offset.rounded())))
        return Self.sizes[max(0,min(Self.sizes.count-1,base+step))]
    }
    func body(content:Content)->some View {
        content.dynamicTypeSize(UIDevice.current.userInterfaceIdiom == .pad ? adjustedSize : systemSize)
    }
}
private enum MobileTab: Hashable { case home, saves, activity, settings }
@MainActor private struct ContentView: View {
    @AppStorage("privacyMode") private var privacyMode=false
    @AppStorage("ipadTextScale") private var ipadTextScale=0.0
    @AppStorage("appFontSelection") private var appFontSelection=AppFontChoice.theme
    @ObservedObject var model: Model
    @ObservedObject private var updates=UpdateMonitor.shared
    @AppStorage("lastPublicUpdateNotice") private var lastPublicUpdateNotice=""
    @State private var updateNotice:PublicUpdateNotice?
    @State private var openUpdaterAfterNotice=false
    @State private var tab: MobileTab = .home
    private enum SettingsPage:Hashable {case updates,garlicSaves,localWorker,accounts,appearance,appIcon,network,diagnostics,language,background,files,experimental,support,credits,fonts,legal}
    @State private var settingsPath:[SettingsPage]=[]
    @State private var showGarlicSavesStats=false
    @State private var showManual = false
    @State private var showConsoleList=false
    @State private var showConsoleManagement=false
    @State private var consoleToForget:LocatedConsole?
    @State private var accountEditor: AccountDraft?
    @State private var deleteAccount: SavedPSNAccount?
    @State private var handoff: HandoffDraft?
    @State private var showDownload=false
    @State private var showRegion=false
    @State private var showUpload=false
    private enum ImportMode {case files,workspace,export}
    private struct ImportRequest:Identifiable {
        let id=UUID()
        let mode:ImportMode
        let operation:GarlicCore.Operation
        let target:String
    }
    // The request is independent of the presentation binding. iOS clears
    // isPresented before delivering the selected URLs.
    @State private var importRequest:ImportRequest?
    @State private var importing=false
    @State private var filePickRequest:ImportRequest?
    @State private var localPickRequest:ImportRequest?
    @State private var importAlert:String?
    @FocusState private var accountFocused:Bool
    private struct SaveDeletionRequest {
        let ids:Set<UUID>
        let groupTitle:String?
        let scope:String?
    }
    @State private var saveDeletion:SaveDeletionRequest?
    @State private var queueRemovalIDs:Set<UUID>=[]
    @State private var selectedExportIDs:Set<UUID>=[]
    @State private var retryQueueID:UUID?
    @State private var cancelQueueID:UUID?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var accent:Color {
        if usesEBT && model.customAccentHex == nil {return EBTColors(scheme:colorScheme).accent}
        return model.effectiveAccent
    }
    private var matchingSkin:LocalSkin? {
        guard let skin=model.activeSkin,skin.scheme==colorScheme else{return nil}
        return skin
    }
    private var buttonColor:Color {
        model.paletteColor("button") ?? (model.activeSkin?.definition.button != nil ? model.activeSkin?.button : nil) ?? (usesEBT ? EBTColors(scheme:colorScheme).accent : model.activeSkin?.accent ?? model.theme.accent)
    }
    private var buttonLabelColor:Color {
        guard let value=Model.colorHex(buttonColor,scheme:colorScheme) else{return .white}
        return SkinDefinition.readableTextColor(on:value)==0 ? .black : .white
    }
    private var surface:Color {
        if let custom=model.paletteColor("card") {return custom}
        if usesEBT && colorScheme == .light {return EBTColors(scheme:colorScheme).panelTop}
        return matchingSkin?.card ?? model.theme.surface(for:colorScheme)
    }
    private var background:Color {
        if let custom=model.paletteColor("background") {return custom}
        if usesEBT {return EBTColors(scheme:colorScheme).base}
        return matchingSkin?.background ?? model.theme.background(for:colorScheme)
    }
    private var usesCustomSurfaces:Bool {
        if model.paletteColor("card") != nil || model.paletteColor("background") != nil {return true}
        if usesEBT {return colorScheme == .light}
        return model.activeSkin != nil || model.theme == .neon
    }
    private var skinListBackground:Color? {usesCustomSurfaces ? background : nil}
    // Layout selection is independent of the current appearance.
    private var usesEBT:Bool {model.activeSkin?.definition.usesNativeEBTLayout == true}
    // Completed batches remain in Activity history, but are not active queue progress.
    private var progress:QueueBatchProgress {
        let batch=model.batchProgress(model.runningOperation ?? model.operation)
        return batch.isComplete ? QueueBatchProgress(phases:[]) : batch
    }
    private var canPresentUpdateNotice:Bool {
        scenePhase == .active && tab == .home && !model.busy && !model.pairing &&
        !model.searching && !model.publishingFiles && !model.downloading && !model.uploading &&
        !updates.busy && !updates.wantsActions && !showDownload && !showUpload && !showRegion &&
        !showBugReport && !showFeedbackOptions && !showGarlicSavesStats &&
        handoff==nil && accountEditor==nil && consoleToForget==nil && saveDeletion==nil &&
        !importing && filePickRequest==nil && localPickRequest==nil && importAlert==nil &&
        queueRemovalIDs.isEmpty && retryQueueID==nil && cancelQueueID==nil
    }
    private var pendingUpdateNotice:PublicUpdateNotice? {
        guard canPresentUpdateNotice else{return nil}
        return PublicUpdateNotice.make(installed:AppBuild.installed,latest:updates.latest,lastShown:lastPublicUpdateNotice)
    }
    // Keep large tab and destination view types out of the root SwiftUI
    // metadata graph. Stable tab tags preserve navigation and view identity.
    private var tabRoot:some View {
        TabView(selection:$tab) {
            NavigationStack { AnyView(home) }.tabItem { Label("Home",systemImage:"house") }.tag(MobileTab.home)
            NavigationStack { AnyView(saves) }.tabItem { Label("Saves",systemImage:"folder") }.tag(MobileTab.saves)
            NavigationStack { AnyView(activity) }.tabItem { Label("Activity",systemImage:"list.bullet.rectangle") }.tag(MobileTab.activity)
            NavigationStack(path:$settingsPath) {
                AnyView(settings).navigationDestination(for:SettingsPage.self){page in settingsDestination(page)}
            }.tabItem { Label("Settings",systemImage:"gearshape") }.badge(updates.updateAvailable ? 1 : 0).tag(MobileTab.settings)
        }
    }
    var body: some View {
        AnyView(tabRoot)
        .tint(accent)
        .onChange(of:tab){_,value in
            saveDeletion=nil
            if value == .home || value == .saves || value == .activity {
                Task{await model.refreshFreeQueue()}
            }
        }
        .environment(\.garlicFontChoice,appFontSelection)
        .environment(\.font,AppFontChoice.font(appFontSelection,style:.body) ?? (usesEBT ? Font.custom("Rajdhani-Regular",size:17,relativeTo:.body) : nil))
        .onChange(of:scenePhase,initial:true) { _, phase in
            model.setForeground(phase == .active)
            if phase == .active {
                model.publishExistingFiles()
                updates.checkOnStartup()
            }
        }
        .task(id:scenePhase) {
            guard scenePhase == .active else{return}
            await model.refreshAccountStatus(force:true)
            while !Task.isCancelled {
                do {try await Task.sleep(for:.seconds(60))} catch{return}
                await model.refreshAccountStatus()
            }
        }
        .task(id:scenePhase) {
            guard scenePhase == .active else{return}
            await updates.refreshReadAccess(force:true)
            while !Task.isCancelled {
                do {try await Task.sleep(for:.seconds(60))} catch{return}
                await updates.refreshReadAccess()
            }
        }
        .onChange(of:updates.readAccessVerified){_,verified in
            if !verified {model.resetDeveloperExperiments()}
        }
        .confirmationDialog("Forget PS5?",isPresented:Binding(get:{consoleToForget != nil},set:{if !$0 {consoleToForget=nil}}),titleVisibility:.visible,presenting:consoleToForget) { result in
            Button("Forget PS5",role:.destructive){model.forgetConsole(result);consoleToForget=nil}
            Button("Cancel",role:.cancel){consoleToForget=nil}
        } message:{_ in
            Text(LocalizedStringKey(DeviceCopy.text("Removes the saved pairing from this device. Downloaded saves, accounts and results are kept.")))
        }
        .sheet(item:$accountEditor) { draft in AccountEditorView(draft:draft,model:model) }
        .sheet(item:$handoff) { draft in
            HandoffView(draft:draft,model:model,accent:accent,buttonColor:buttonColor,surface:surface,background:background,showCovers:downloadGameCovers) { ids,target in
                model.operation=draft.operation
                model.queueHandoff(ids,operation:draft.operation,target:target)
                tab = .activity
            }
        }
        .sheet(isPresented:$showDownload) { DownloadView(model:model,onSaves:{showDownload=false;model.operation = .decrypt;tab = .saves}) }
        .sheet(isPresented:$showRegion) {RegionView(model:model,onQueued:{showRegion=false;model.operation = .encrypt;tab = .activity})}
        .sheet(isPresented:$showUpload) {UploadReviewView(model:model)}
        .sheet(isPresented:$showBugReport) {BugReportView(model:model)}
        .sheet(item:$updateNotice,onDismiss:{
            if openUpdaterAfterNotice {
                openUpdaterAfterNotice=false
                openSettings(.updates)
            }
        }) { notice in
            PublicUpdateNoticeView(notice:notice,accent:accent,buttonColor:buttonColor,buttonLabelColor:buttonLabelColor,surface:surface,background:background,onViewUpdate:{
                openUpdaterAfterNotice=true
                updateNotice=nil
            },onLater:{updateNotice=nil})
            .onAppear {lastPublicUpdateNotice=notice.id}
        }
        .task(id:pendingUpdateNotice?.id) {
            guard let notice=pendingUpdateNotice,updateNotice==nil else{return}
            do {try await Task.sleep(for:.milliseconds(400))} catch{return}
            guard !Task.isCancelled,pendingUpdateNotice?.id==notice.id,updateNotice==nil else{return}
            updateNotice=notice
        }
        .onChange(of:canPresentUpdateNotice){_,allowed in
            if !allowed {updateNotice=nil}
        }
        .sheet(item:$filePickRequest) {request in
            SaveDocumentPicker(folders:false,onPick:{urls in
                model.reportImportEvent("File picker returned \(urls.count) item(s). Preparing…")
                model.importFiles(urls,operation:request.operation,target:request.target)
                filePickRequest=nil
            },onCancel:{
                filePickRequest=nil
                model.reportImportEvent("File selection cancelled.")
            }).id(request.id)
        }
        .sheet(item:$localPickRequest) {request in
            LocalSaveZIPPicker(operation:request.operation,onPick:{urls in
                model.reportImportEvent("Selected \(urls.count) local ZIP(s). Preparing…")
                model.importFiles(urls,operation:request.operation,target:request.target)
                localPickRequest=nil
            },onCancel:{localPickRequest=nil})
        }
        .fileImporter(isPresented:$importing,
                      allowedContentTypes:[.folder],
                      allowsMultipleSelection:false,
                      onCompletion:{ result in
            finishImport(result)
        },onCancellation:{
            importRequest=nil
            model.reportImportEvent("File selection cancelled.")
        })
        .alert(LocalizedStringKey(cancelQueueID != nil ? "Cancel batch locally?" : (retryQueueID != nil ? "Requeue selected saves?" : "Remove from queue?")),isPresented:Binding(get:{!queueRemovalIDs.isEmpty || retryQueueID != nil || cancelQueueID != nil},set:{if !$0 {queueRemovalIDs=[];retryQueueID=nil;cancelQueueID=nil}})) {
            if let id=cancelQueueID {
                Button("Cancel batch locally",role:.destructive) {cancelQueueID=nil;Task{await model.cancelQueueBatch(id)}}
            } else if let id=retryQueueID {
                Button(LocalizedStringKey(model.retryQueueLabel(id))) {model.retryFailedBatch(id);retryQueueID=nil}
            } else {
                Button("Remove",role:.destructive) {model.removeQueueItems(queueRemovalIDs);queueRemovalIDs=[]}
            }
            Button("Keep batch",role:.cancel){queueRemovalIDs=[];retryQueueID=nil;cancelQueueID=nil}
        } message:{
            Text(model.localized(cancelQueueID != nil ? "Pause processing and remove this batch from the local queue. Other saves remain queued. An accepted server job may continue. Original files are kept." : (retryQueueID != nil ? (retryQueueID.map{model.retryQueueDescription($0)} ?? "") : model.queueRemovalDescription(queueRemovalIDs))))
        }
        .alert("Cannot import yet",isPresented:Binding(get:{importAlert != nil},set:{if !$0 {importAlert=nil}})) {
            Button("OK",role:.cancel){
                importAlert=nil
                if model.operation != .decrypt && model.psnAccounts.selected==nil {accountFocused=true}
            }
        } message: {Text(model.localized(privacyMode ? "Import could not be completed. Turn off Privacy Mode to view details." : importAlert ?? ""))}
        .environment(\.garlicScreenPalette,GarlicScreenPalette(card:usesCustomSurfaces ? surface : nil,background:skinListBackground,button:buttonColor))
    }
    private func openImport(_ mode:ImportMode) {
        guard !importing,filePickRequest==nil,localPickRequest==nil else{return}
        let op:GarlicCore.Operation=mode == .workspace ? .encrypt : model.operation
        do {
            let target:String
            if mode == .export {
                guard !model.busy,!model.publishingFiles else{throw WorkerError.invalid("Finish active work before exporting.")}
                target=""
            } else {
                target=try model.importTarget(for:op)
            }
            accountFocused=false
            let request=ImportRequest(mode:mode,operation:op,target:target)
            model.reportImportEvent("Choose "+(mode == .files ? "save files" : "a folder")+" for "+(mode == .export ? "export" : op.rawValue)+".")
            if mode == .files {filePickRequest=request}
            else {importRequest=request;importing=true}
        } catch {
            model.reportImportEvent(error.localizedDescription)
            importAlert=error.localizedDescription
        }
    }
    private func openLocalZIPs() {
        guard !importing,filePickRequest==nil,localPickRequest==nil else{return}
        do {
            let op=model.operation
            let target=try model.importTarget(for:op)
            accountFocused=false
            localPickRequest=ImportRequest(mode:.files,operation:op,target:target)
        } catch {
            model.reportImportEvent(error.localizedDescription)
            importAlert=error.localizedDescription
        }
    }
    private func finishImport(_ result:Result<[URL],Error>) {
        let request=importRequest
        importRequest=nil
        importing=false
        switch result {
        case .failure(let error):
            model.reportImportEvent("File selection failed: "+error.localizedDescription)
            if request?.mode == .export {model.workspacePickerError(error)}
        case .success(let urls):
            guard let request else {
                model.reportImportEvent("File picker returned files without an import request. Tap Import files again.")
                return
            }
            guard !urls.isEmpty else {
                model.reportImportEvent("No files selected. Tap Import files again.")
                return
            }
            model.reportImportEvent("File picker returned \(urls.count) item(s). Preparing…")
            if request.mode == .files {
                tab = .saves
                model.importFiles(urls,operation:request.operation,target:request.target)
            } else if let url=urls.first {
                if request.mode == .workspace && !model.folderImportEnabled {
                    model.reportImportEvent("Experimental folder import is disabled.")
                    return
                }
                model.importWorkspace(url,export:request.mode == .export,target:request.target)
            }
        }
    }
    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment:.leading,spacing:12,content:content)
            .padding(16).frame(maxWidth:.infinity,alignment:.leading)
            .modifier(EBTCardStyle(enabled:usesEBT && model.paletteColor("card")==nil,fallback:surface))
    }
    @ViewBuilder private func consoleActions(_ result:LocatedConsole)->some View {
        let paired=ConsoleApprovalStore.exists(result.info.hostID)
        if !model.isSelectedConsole(result) {
            Button {model.selectConsole(result)} label:{Label("Switch PS5",systemImage:"arrow.left.arrow.right")}
                .disabled(!model.canManageConsoles)
        }
        Button {model.pairDiscoveredConsole(result)} label:{
            Label(LocalizedStringKey(paired ? "Re-Pair PS5" : "Pair PS5"),systemImage:paired ? "arrow.clockwise" : "link")
        }.disabled(!model.canManageConsoles || !model.transferBackendReady)
        if paired {
            Button(role:.destructive){consoleToForget=result} label:{Label("Forget PS5",systemImage:"trash")}
                .disabled(!model.canManageConsoles)
        }
    }
    private func discoveredConsoleRow(_ result:LocatedConsole)->some View {
        let paired=ConsoleApprovalStore.exists(result.info.hostID)
        let selected=model.isSelectedConsole(result)
        return Button {model.selectConsole(result)} label:{
            HStack(spacing:10) {
                Image(systemName:"gamecontroller").foregroundStyle(accent)
                VStack(alignment:.leading,spacing:3) {
                    Text(ConsoleInfo.privacyDisplayName(result.info.name,enabled:privacyMode)).garlicFont(.subheadline)
                    Text(LocalizedStringKey(paired ? "Paired" : "Discovered, not paired"))
                        .garlicFont(.caption).foregroundStyle(paired ? Color.green : Color.secondary)
                    if !privacyMode {Text(result.ip).garlicFont(.caption2).foregroundStyle(.secondary)}
                }
                Spacer(minLength:8)
                if selected {Image(systemName:"checkmark.circle.fill").foregroundStyle(accent)}
            }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!model.canManageConsoles)
        .contextMenu {consoleActions(result)}
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
    @ViewBuilder private var consoleSwitcher:some View {
        let consoles=model.discoveredConsoles
        if !consoles.isEmpty {
            DisclosureGroup(isExpanded:$showConsoleList) {
                VStack(alignment:.leading,spacing:12) {
                    ForEach(consoles,id:\.info.hostID){result in
                        discoveredConsoleRow(result)
                    }
                    Button("Search all PS5s"){model.discover(fullSearch:true)}
                        .disabled(!model.canManageConsoles)
                }.padding(.top,8)
            } label:{
                HStack {
                    Label("Discovered PS5s",systemImage:"gamecontroller")
                    Spacer()
                    Text(consoles.count,format:.number).garlicFont(.caption).foregroundStyle(.secondary)
                }.garlicFont(.subheadline)
            }
            .onAppear{if model.selectedConsole==nil {showConsoleList=true}}
            .onChange(of:model.selectedConsole?.info.hostID){_,host in if host==nil {showConsoleList=true}}
        }
    }
    private var consoleSummary:some View {
        HStack(alignment:.center,spacing:12) {
            Image(systemName:"gamecontroller.fill").font(.system(size:usesEBT ? 30 : 26)).foregroundStyle(accent).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:4) {
                Text(model.selectedConsole.map{ConsoleInfo.privacyDisplayName($0.info.name,enabled:privacyMode)} ?? model.localized(model.searching ? "Locating PS5…" : "Find your PS5")).garlicFont(.headline)
                Text(model.localized(model.selectedConsole.map{ConsoleApprovalStore.exists($0.info.hostID) ? "Paired" : "Discovered, not paired"} ?? "Not connected"))
                    .garlicFont(.caption).foregroundStyle(model.uploadConsolePaired ? Color.green : Color.secondary)
                if let selected=model.selectedConsole {
                    Text(model.localized("Firmware \(JBFirmware(selected.info.firmware)?.description ?? model.localized("Unknown"))"))
                        .garlicFont(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength:4)
            if model.searching {ProgressView()}
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .contentShape(Rectangle())
        .contextMenu {if let selected=model.selectedConsole {consoleActions(selected)}}
    }
    @ViewBuilder private var consoleManagementControls:some View {
        if usesEBT { EBTRadar(searching:model.searching,connected:model.selectedConsole != nil) }
        if let selected=model.selectedConsole,!privacyMode {
            Text(verbatim:selected.ip).garlicFont(.caption).foregroundStyle(.secondary)
        }
        Button { model.discover() } label: {
            Label(LocalizedStringKey(model.searching ? "Searching…" : "Locate PS5"),systemImage:"magnifyingglass").frame(maxWidth:.infinity)
        }.buttonStyle(.borderedProminent).tint(buttonColor).disabled(!model.canManageConsoles)
        .contextMenu {
            Button("Search all PS5s"){model.discover(fullSearch:true)}
                .disabled(!model.canManageConsoles)
        }
        consoleSwitcher
        DisclosureGroup("Enter IP manually",isExpanded:$showManual) {
            PrivacyTextField("192.168.x.x",text:$model.consoleIP).keyboardType(.decimalPad).textFieldStyle(.roundedBorder)
            Button("Check address") { model.discover(manual:true) }.disabled(!model.canManageConsoles)
        }.garlicFont(.subheadline)
        if usesEBT {
            Divider().overlay(accent.opacity(0.35))
            EBTSectionTitle(kicker:"CONSOLE SECURITY",title:"Pairing Status",symbol:"shield.checkered")
        }
        if model.selectedConsole != nil {
            Button { model.pairConsole() } label: {
                Label(LocalizedStringKey(model.pairing ? "Pairing…" : (model.uploadConsolePaired ? "Re-Pair PS5" : "Pair PS5")),systemImage:"link").frame(maxWidth:.infinity)
            }.buttonStyle(.bordered).tint(buttonColor).disabled(!model.canManageConsoles || !model.transferBackendReady)
        }
        if !model.pairingStatus.isEmpty { Text(model.displayStatus(model.pairingStatus,privateMode:privacyMode)).garlicFont(.caption).textSelection(.enabled) }
        if model.pairing { Button("Cancel pairing",role:.cancel) {model.cancel()} }
    }
    private var home: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:12) {
                if usesEBT {
                    EBTBrand(logo:model.activeSkin?.mascot)
                } else {
                    HStack(spacing:12) {
                        if let data=model.activeSkin?.mascot,let image=UIImage(data:data) {
                            Image(uiImage:image).resizable().scaledToFit().frame(width:60,height:60).accessibilityHidden(true)
                        }
                        VStack(alignment:.leading,spacing:3) {
                            Text("GarlicTransfer").garlicFont(.largeTitle,weight:.bold).accessibilityAddTraits(.isHeader)
                        }
                    }
                }
                panel {
                    if model.uploadConsolePaired {
                        DisclosureGroup(isExpanded:$showConsoleManagement) {
                            VStack(alignment:.leading,spacing:12) {
                                consoleManagementControls
                            }.padding(.top,8)
                        } label:{
                            consoleSummary
                        }
                        .tint(accent)
                        .onChange(of:model.pairing){_,active in if active {showConsoleManagement=true}}
                    } else {
                        consoleSummary
                        consoleManagementControls
                    }
                    Divider()
                    HStack {
                        Image(systemName:model.transferOracleStatusVerified ? "checkmark.shield.fill" : "exclamationmark.circle")
                            .foregroundStyle(model.transferOracleStatusVerified ? Color.green : Color.orange)
                        VStack(alignment:.leading,spacing:3) {
                            if !model.transferOracleStatusVerified || model.useLocalTransferOracle {
                                Text("Transfer Oracle").garlicFont(.caption).foregroundStyle(.secondary)
                            }
                            if model.transferOracleVolunteerBlocked {
                                Text("Stop the volunteer worker before transferring saves to or from that PS5.").garlicFont(.subheadline)
                            } else {
                                Text(model.localized(model.useLocalTransferOracle ? (model.transferBackendReady ? "Personal Jailbreak Helper selected" : "Select a JB PS5") : model.garlicSavesHomeAuthorizationLabel)).garlicFont(.subheadline)
                            }
                        }
                        Spacer()
                        if !model.transferOracleStatusVerified { Button("Configure") { openSettings(model.transferOracleVolunteerBlocked ? .localWorker : .garlicSaves) } }
                    }
                }
                .onAppear {showConsoleManagement=false}
                .onChange(of:model.uploadConsolePaired){_,_ in
                    // Unpaired consoles always show the setup controls.
                    // A newly paired console starts with its summary collapsed.
                    showConsoleManagement=false
                }
                if model.showTransferFreeQueueNotice || (updates.previewsNonPriority && model.officialHostedQueue && !model.useLocalTransferOracle) {
                    panel {FreeQueueNotice(model:model)}
                }
                if model.useLocalWorker || model.useLocalTransferOracle {
                    panel {
                        HStack {
                            Image(systemName:"gamecontroller").foregroundStyle(accent)
                            VStack(alignment:.leading,spacing:4){
                                Text("Personal Jailbreak Helper").garlicFont(.headline)
                                if let config=model.localConfig {
                                    Text(privacyMode ? "Configured — IP hidden" : "Configured — "+config.ip).garlicFont(.caption).foregroundStyle(.secondary)
                                    Text("Worker configuration is separate from transfer pairing. Run JB diagnostics to verify the live connection.").garlicFont(.caption).foregroundStyle(.secondary)
                                }else{Text("No local console configured").garlicFont(.caption).foregroundStyle(.secondary)}
                            }
                            Spacer()
                        }
                        Button("Configure JB Worker"){openSettings(.localWorker)}
                        if let config=model.localConfig {
                            Button("Check JB PS5 for transfers"){
                                model.consoleIP=config.ip;model.discover(manual:true)
                            }.disabled(!model.canManageConsoles)
                            Text("Download and upload still require Sony discovery and console pairing; a worker greeting alone does not authorize transfers.").garlicFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Text("Transfer saves").garlicFont(.headline).foregroundStyle(usesEBT ? accent : Color.primary).accessibilityAddTraits(.isHeader)
                LazyVGrid(columns:homeActionColumns,spacing:8) {
                    tile("Download",symbol:"arrow.down.to.line",detail:"From your PS5",enabled:model.canDownload) {showDownload=true}
                    tile("Upload",symbol:"arrow.up.to.line",detail:"To your PS5",enabled:model.canDownload) {showUpload=true}
                }
                Text("Manage saves").garlicFont(.headline).foregroundStyle(usesEBT ? accent : Color.primary).accessibilityAddTraits(.isHeader)
                LazyVGrid(columns:homeActionColumns,spacing:8) {
                    tile("Decrypt",symbol:"lock.open",detail:"Unlock a save",enabled:!model.busy,compact:true) {choose(.decrypt)}
                    tile("Encrypt",symbol:"lock",detail:"Prepare a save",enabled:!model.busy,compact:true) {choose(.encrypt)}
                    tile("Resign",symbol:"person.crop.circle.badge.checkmark",detail:"Change save owner",enabled:!model.busy,compact:true) {choose(.resign)}
                    tile("ReRegion",symbol:"globe",detail:"Change save region",enabled:!model.busy,compact:true) {showRegion=true}
                }
                if usesEBT {
                    Button { tab = .saves } label: { EBTLibraryAction() }.buttonStyle(.plain)
                }
                panel {
                    HStack {
                        if usesEBT { EBTSectionTitle(kicker:"ACTIVITY / DIAGNOSTICS",title:"Transfer Activity",symbol:"clock") }
                        else { Text("Recent activity").garlicFont(.headline) }
                        Spacer()
                        Button("View all") { tab = .activity }.garlicFont(.caption)
                    }
                    Text(model.displayStatus(model.status,privateMode:privacyMode)).garlicFont(.subheadline)
                    if progress.total>0 {
                        ProgressView(value:Double(progress.done),total:Double(progress.total)).tint(.green)
                        Text("\(progress.done) of \(progress.total) in current batch").garlicFont(.caption).foregroundStyle(.secondary)
                    }
                }
                if usesEBT { EBTGuide() }
                Text("Original downloads are preserved on this device.")
                    .garlicFont(.caption).foregroundStyle(.secondary)
            }.padding(16)
        }
        .background { if usesEBT && model.paletteColor("background")==nil { EBTBackdrop().ignoresSafeArea() } else { background.ignoresSafeArea() } }
        .toolbar(.hidden,for:.navigationBar)

    }
    private var homeActionColumns:[GridItem] {Array(repeating:GridItem(.flexible(),spacing:8),count:dynamicTypeSize.isAccessibilitySize ? 1 : 2)}
    private func tile(_ title:String,symbol:String,detail:String,enabled:Bool,compact:Bool=false,action:@escaping () -> Void) -> some View {
        Button(action:action) {
            VStack(spacing:5) {
                Image(systemName:symbol).font(.system(size:compact ? 20 : 26)).foregroundStyle(enabled ? accent : Color.gray).accessibilityHidden(true)
                Text(LocalizedStringKey(title)).garlicFont(.subheadline,weight:.bold).foregroundStyle(.primary)
                Text(LocalizedStringKey(detail)).garlicFont(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }.padding(.vertical,compact ? 10 : 14).padding(.horizontal,8).frame(maxWidth:.infinity,minHeight:compact ? 76 : 94)
                .modifier(EBTCardStyle(enabled:usesEBT && model.paletteColor("card")==nil,fallback:surface,quickAction:true))
        }.buttonStyle(.plain).disabled(!enabled)
            .accessibilityLabel(Text(LocalizedStringKey(title)))
            .accessibilityHint(Text(LocalizedStringKey(detail)))
    }
    private func choose(_ operation: GarlicCore.Operation) {
        guard !model.busy else { return }
        model.operation = operation
        tab = .saves
    }
    @State private var saveGameSearch=""
    @AppStorage("downloadGameCovers") private var downloadGameCovers=false
    @AppStorage("expandedSaveGameGroups") private var expandedSaveGameGroups=""
    private var expandedGameKeys:Set<String> {Set(expandedSaveGameGroups.split(separator:"|").map(String.init))}
    private func setExpandedGameKeys(_ keys:Set<String>) {expandedSaveGameGroups=keys.sorted().joined(separator:"|")}
    private func groupExpansion(_ key:String)->Binding<Bool> {
        Binding(get:{expandedGameKeys.contains(key)},set:{expanded in
            var keys=expandedGameKeys
            if expanded {keys.insert(key)} else {keys.remove(key)}
            setExpandedGameKeys(keys)
        })
    }
    private func groupControls(_ keys:[String])->some View {
        HStack {
            Button("Expand All"){setExpandedGameKeys(expandedGameKeys.union(keys))}.buttonStyle(.borderless)
            Spacer()
            Button("Collapse All"){setExpandedGameKeys(expandedGameKeys.subtracting(keys))}.buttonStyle(.borderless)
        }.garlicFont(.subheadline)
    }
    private func groupTitle(_ id:String)->String {
        if id=="imported" {return "Imported saves"}
        return GameTitles.name(id)
    }
    private func gameGroupLabel(_ title:String,id:String,count:Int)->some View {
        HStack(spacing:12) {
            GameCoverThumbnail(titleID:id,accent:accent,enabled:downloadGameCovers)
            VStack(alignment:.leading,spacing:3) {
                Text(title).garlicFont(.subheadline,weight:.semibold).foregroundStyle(.primary)
                (Text(verbatim:id=="imported" ? "" : id+" · ")+(count==1 ? Text("\(count) save") : Text("\(count) saves")))
                    .garlicFont(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical,3)
    }
    private func localDate(_ url:URL?)->Date? {
        guard let url else{return nil}
        return try? url.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
    }
    private func originalGameGroups(search:String)->[SaveGameGroup<DownloadedFile>] {
        SaveGameGrouping.groups(model.downloadedFiles,key:{SaveGameGrouping.titleID($0.title) ?? "imported"},
            title:groupTitle,date:{localDate(model.downloadedURL($0))},search:search,
            values:{[$0.name,$0.displayOwner,$0.title]})
    }
    private struct OriginalDownloadGroup:Identifiable {
        let id:String
        let date:Date?
        let entries:[DownloadedFile]
    }
    private func originalDownloadGroups(_ files:[DownloadedFile])->[OriginalDownloadGroup] {
        let groups=Dictionary(grouping:files){file in
            file.downloadSelectionID?.uuidString ?? model.downloadedURL(file).deletingLastPathComponent().lastPathComponent
        }
        return groups.map { id,entries in
            let date=entries.compactMap(\.downloadedAt).min() ?? entries.compactMap { file -> Date? in
                let folder=model.downloadedURL(file).deletingLastPathComponent()
                return (try? folder.resourceValues(forKeys:[.creationDateKey]).creationDate) ?? localDate(model.downloadedURL(file))
            }.min()
            return OriginalDownloadGroup(id:id,date:date,entries:entries)
        }.sorted { lhs,rhs in
            let a=lhs.date ?? .distantPast,b=rhs.date ?? .distantPast
            return a==b ? lhs.id<rhs.id : a>b
        }
    }
    private struct OriginalOwnerGroup:Identifiable {
        let id:String
        let name:String
        let entries:[DownloadedFile]
    }
    private func originalOwnerGroups(_ files:[DownloadedFile])->[OriginalOwnerGroup] {
        Dictionary(grouping:files){$0.owner.lowercased()}.map { id,entries in
            let named=entries.first(where:{$0.ownerName?.isEmpty==false})
            return OriginalOwnerGroup(id:id,name:named?.displayOwner ?? entries.first?.displayOwner ?? "",entries:entries)
        }.sorted { lhs,rhs in
            let order=lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id<rhs.id : order == .orderedAscending
        }
    }
    private func ownerExpansionKey(_ game:String,_ owner:String)->String {
        "original-owner:"+game+":"+owner
    }
    private func downloadExpansionKey(_ game:String,_ owner:String,_ download:String)->String {
        "original-download:"+game+":"+owner+":"+download
    }
    private func saveGroupActions(_ key:String,ids:Set<UUID>,eligible:Set<UUID>=[],queueEnabled:Bool=false)->SaveGroupActionState {
        SaveGroupActionState(key:key,ids:ids,eligible:eligible,deletable:model.deletableSaveIDs,queueEnabled:queueEnabled,deleteEnabled:model.canManageSaves)
    }
    @ViewBuilder private func originalOwnerDownloads(game:String,owner:OriginalOwnerGroup,visibleIDs:Set<UUID>,eligible:Set<UUID>)->some View {
        let sessions=originalDownloadGroups(owner.entries)
        ForEach(sessions){session in
            let visible=session.entries.filter{visibleIDs.contains($0.id)}
            if !visible.isEmpty {
                let ids=Set(session.entries.map(\.id))
                let actions=saveGroupActions(downloadExpansionKey(game,owner.id,session.id),ids:ids,eligible:eligible,queueEnabled:model.canQueueDownloads)
                let count=actions.queueCount
                DisclosureGroup(isExpanded:groupExpansion(downloadExpansionKey(game,owner.id,session.id))) {
                    Button("Queue this download (\(count))") {model.queueDownloads(ids)}
                        .buttonStyle(.borderless).disabled(!actions.canQueue)
                    Button("Resign encrypted saves"){handoff=HandoffDraft(operation:.resign,scopedIDs:ids)}.buttonStyle(.borderless).disabled(!model.canQueueDownloads)
                    ForEach(visible){file in originalSaveRow(file,eligible:eligible.contains(file.id))}
                } label:{
                    VStack(alignment:.leading,spacing:3) {
                        if session.id==sessions.first?.id {Text("Latest download").garlicFont(.caption,weight:.semibold).foregroundStyle(accent)}
                        if let date=session.date {
                            Text(date.formatted(date:.abbreviated,time:.standard)).garlicFont(.subheadline,weight:.semibold)
                        } else {
                            Text("Download date unavailable").garlicFont(.subheadline,weight:.semibold)
                        }
                        (session.entries.count==1 ? Text("1 save") : Text("\(session.entries.count) saves"))
                            .garlicFont(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth:.infinity,alignment:.leading)
                    .contentShape(Rectangle())
                    .contextMenu {
                        Button {
                            model.queueDownloads(ids)
                        } label:{
                            Label("Queue all from download (\(count))",systemImage:"tray.and.arrow.down")
                        }.disabled(!actions.canQueue)
                        dateDeleteAction(ids,date:session.date,scope:model.localized("Downloaded PS5 originals"),enabled:actions.canDelete)
                    }
                    // Rebuild the native menu when this date's membership or permissions change.
                    .id(actions)
                }
            }
        }
    }
    @ViewBuilder private func originalDownloadRows(_ group:SaveGameGroup<DownloadedFile>,allFiles:[DownloadedFile],eligible:Set<UUID>)->some View {
        let owners=originalOwnerGroups(allFiles)
        let visibleIDs=Set(group.entries.map(\.id))
        ForEach(Array(owners.enumerated()),id:\.element.id){index,owner in
            if owner.entries.contains(where:{visibleIDs.contains($0.id)}) {
                DisclosureGroup(isExpanded:groupExpansion(ownerExpansionKey(group.id,owner.id))) {
                    originalOwnerDownloads(game:group.id,owner:owner,visibleIDs:visibleIDs,eligible:eligible)
                } label:{
                    VStack(alignment:.leading,spacing:3) {
                        if privacyMode {
                            Text("User \(index+1)").garlicFont(.subheadline,weight:.semibold)
                        } else {
                            Text(owner.name).garlicFont(.subheadline,weight:.semibold)
                        }
                        (owner.entries.count==1 ? Text("1 save") : Text("\(owner.entries.count) saves"))
                            .garlicFont(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
    private func originalExpansionKeys(_ game:String,files:[DownloadedFile])->[String] {
        ["original:"+game]+originalOwnerGroups(files).flatMap{owner in
            [ownerExpansionKey(game,owner.id)]+originalDownloadGroups(owner.entries).map{downloadExpansionKey(game,owner.id,$0.id)}
        }
    }
    private var downloadedGameSection:some View {
        Section("Downloaded PS5 Originals") {
            let eligible=Set(model.queueableDownloads.map(\.id))
            let groups=originalGameGroups(search:saveGameSearch)
            let allGroups=Dictionary(grouping:model.downloadedFiles){SaveGameGrouping.titleID($0.title) ?? "imported"}
            if groups.isEmpty {Text("No matching downloaded saves.").garlicFont(.caption).foregroundStyle(.secondary)}
            else {
                groupControls(groups.flatMap{group in
                    originalExpansionKeys(group.id,files:allGroups[group.id] ?? group.entries)
                })
            }
            ForEach(groups){group in
                let ids=Set((allGroups[group.id] ?? group.entries).map(\.id))
                let actions=saveGroupActions("original:"+group.id,ids:ids)
                DisclosureGroup(isExpanded:groupExpansion("original:"+group.id)) {
                    originalDownloadRows(group,allFiles:allGroups[group.id] ?? group.entries,eligible:eligible)
                } label:{
                    gameGroupLabel(group.title,id:group.id,count:group.entries.count)
                        .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                        .contextMenu {
                            Button(role:.destructive) {
                                let ids=Set(originalGameGroups(search:"").first(where:{$0.id==group.id})?.entries.map(\.id) ?? [])
                                requestGroupDeletion(ids,title:group.title,scope:"Downloaded PS5 originals")
                            } label:{Label("Delete all saves in this group",systemImage:"trash")}
                            .disabled(!actions.canDelete)
                        }
                        .id(actions)
                }
            }
        }
    }
    private func requestGroupDeletion(_ ids:Set<UUID>,title:String,scope:String) {
        guard model.canManageSaves,!ids.isEmpty,ids.isSubset(of:model.deletableSaveIDs) else{return}
        saveDeletion=SaveDeletionRequest(ids:ids,groupTitle:title,scope:scope)
    }
    @ViewBuilder private func dateDeleteAction(_ ids:Set<UUID>,date:Date?,scope:String,enabled:Bool)->some View {
        Button(role:.destructive) {
            requestGroupDeletion(ids,title:date?.formatted(date:.abbreviated,time:.standard) ?? model.localized("Save date unavailable"),scope:scope)
        } label:{
            Label("Delete all saves from this date",systemImage:"trash")
        }.disabled(!enabled)
    }
    @ViewBuilder private func individualDeleteAction(_ id:UUID)->some View {
        Button(role:.destructive){
            guard model.canDeleteSave(id) else{return}
            saveDeletion=SaveDeletionRequest(ids:[id],groupTitle:nil,scope:nil)
        } label:{Label("Delete local save",systemImage:"trash")}
            .disabled(!model.canDeleteSave(id))
    }
    private func originalSaveRow(_ file:DownloadedFile,eligible:Bool)->some View {
    VStack(alignment:.leading,spacing:5) {
        Text(file.gameName).garlicFont(.headline)
        Text(privacyMode ? file.title : "\(file.title) · \(file.displayOwner)").garlicFont(.caption).foregroundStyle(.secondary)
        Text(file.name).garlicFont(.subheadline)
        Text("\(Double(file.size)/1048576,format:.number.precision(.fractionLength(1))) MiB").garlicFont(.caption).foregroundStyle(.secondary)
        if let date=try? model.downloadedURL(file).resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate {
            Text(model.localized("Local file date")+" · "+date.formatted(date:.abbreviated,time:.shortened)).garlicFont(.caption2).foregroundStyle(.secondary)
        }
        Button("Queue for decryption") {model.queueDownloaded(file)}.buttonStyle(.borderless).disabled(!model.canQueueDownloads || !eligible)
        Button("Resign encrypted save"){handoff=HandoffDraft(operation:.resign,initial:file.id,scopedIDs:[file.id])}.buttonStyle(.borderless).disabled(!model.canQueueDownloads)
        ShareLink(item:model.downloadedURL(file)) {Label("Export original",systemImage:"square.and.arrow.up")}.buttonStyle(.borderless)
        Button(role:.destructive){saveDeletion=SaveDeletionRequest(ids:[file.id],groupTitle:nil,scope:nil)} label:{Label("Delete local save",systemImage:"trash")}.buttonStyle(.borderless).disabled(!model.canDeleteSave(file.id))
        let linked=model.linkedSaveIDs(file.id).count
        if linked>0 {Text("Includes \(linked) linked result(s) if deleted.").garlicFont(.caption).foregroundStyle(.secondary)}
    }
    .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
    .contextMenu {individualDeleteAction(file.id)}
    }
    private func resultGameGroups(search:String)->[SaveGameGroup<Item>] {
        let originals=Dictionary(model.downloadedFiles.map{($0.id,$0.title)},uniquingKeysWith:{first,_ in first})
        let items=Dictionary(model.items.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        let completed=model.items.filter{$0.phase=="done" && $0.operation==model.operation}
        return SaveGameGrouping.groups(completed,key:{item in
            SaveGameGrouping.resolve(item.id,target:{items[$0]?.targetTitleID},parent:{items[$0]?.sourceResultID},original:{originals[$0]}) ?? "imported"
        },title:groupTitle,date:{localDate(model.resultURL($0))},search:search,values:{[$0.filename,$0.ownerID ?? ""]})
    }
    private struct ResultDateGroup:Identifiable {
        let id:String
        let date:Date?
        let entries:[Item]
    }
    private struct ResultOwnerGroup:Identifiable {
        let id:String
        let name:String
        let entries:[Item]
    }
    private func resultOwnerGroups(_ entries:[Item])->[ResultOwnerGroup] {
        let originals=Dictionary(model.downloadedFiles.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        let accounts=model.psnAccounts.accounts
        func accountID(_ item:Item)->String? {
            guard let id=item.ownerID?.lowercased(),AccountID.valid(id),id != "0000000000000000" else{return nil}
            return id
        }
        let grouped=Dictionary(grouping:entries){item -> String in
            let original=item.sourceResultID.flatMap{originals[$0]}
            if let original {
                // Match the Originals user grouping. Reading a save's Account
                // ID must not split a console user into additional rows.
                return "console:"+original.owner.lowercased()
            }
            if let account=accountID(item) {return "account:"+account}
            // Never combine unrelated saves whose owner is unknown.
            return "unknown:"+item.id.uuidString
        }
        return grouped.map{id,items in
            let sources=items.compactMap{$0.sourceResultID.flatMap{originals[$0]}}
            let original=sources.first(where:{$0.ownerName?.isEmpty==false}) ?? sources.first
            let account=items.compactMap{accountID($0)}.first
            let saved=account.flatMap{value in accounts.first(where:{$0.accountID.lowercased()==value})}
            let name=original?.displayOwner ?? saved?.name ?? account ?? model.localized("Unknown user")
            return ResultOwnerGroup(id:id,name:name,entries:items)
        }.sorted{lhs,rhs in
            let order=lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id<rhs.id : order == .orderedAscending
        }
    }
    private func resultDateGroups(_ entries:[Item])->[ResultDateGroup] {
        let originals=Dictionary(model.downloadedFiles.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        let grouped=Dictionary(grouping:entries){item -> String in
            let original=item.sourceResultID.flatMap{originals[$0]}
            let selection=original.map{file in
                file.downloadSelectionID?.uuidString ?? model.downloadedURL(file).deletingLastPathComponent().lastPathComponent
            }
            let session=SaveGameGrouping.sessionKey(id:item.id,importSession:item.importSessionID,batch:item.batchID,originalSelection:selection)
            return item.operation == .decrypt ? session : session+":"+item.account.lowercased()
        }
        return grouped.map{id,items in
            let date=items.compactMap{$0.importedAt ?? $0.completedAt ?? localDate(model.resultURL($0))}.min()
            return ResultDateGroup(id:id,date:date,entries:items)
        }.sorted{lhs,rhs in
            let a=lhs.date ?? .distantPast,b=rhs.date ?? .distantPast
            return a==b ? lhs.id<rhs.id : a>b
        }
    }
    private func resultOwnerKey(_ game:String,_ owner:String)->String {"result:decrypt:"+game+":owner:"+owner}
    private func resultDateKey(_ game:String,_ owner:String,_ date:String)->String {resultOwnerKey(game,owner)+":date:"+date}
    private func resultExpansionKeys(_ game:String,entries:[Item])->[String] {
        resultOwnerGroups(entries).flatMap{owner in
            [resultOwnerKey(game,owner.id)]+resultDateGroups(owner.entries).map{resultDateKey(game,owner.id,$0.id)}
        }
    }
    @ViewBuilder private func datedDecryptedRows(_ group:SaveGameGroup<Item>,all:[Item])->some View {
        let visible=Set(group.entries.map(\.id))
        let owners=resultOwnerGroups(all)
        ForEach(Array(owners.enumerated()),id:\.element.id){index,owner in
            if owner.entries.contains(where:{visible.contains($0.id)}) {
                DisclosureGroup(isExpanded:groupExpansion(resultOwnerKey(group.id,owner.id))) {
                    decryptedOwnerDates(game:group,owner:owner,visible:visible)
                } label:{
                    VStack(alignment:.leading,spacing:3) {
                        if privacyMode {Text("User \(index+1)").garlicFont(.subheadline,weight:.semibold)}
                        else {Text(owner.name).garlicFont(.subheadline,weight:.semibold)}
                        (owner.entries.count==1 ? Text("1 save") : Text("\(owner.entries.count) saves")).garlicFont(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
    @ViewBuilder private func decryptedOwnerDates(game:SaveGameGroup<Item>,owner:ResultOwnerGroup,visible:Set<UUID>)->some View {
        ForEach(resultDateGroups(owner.entries)){session in
            let matching=session.entries.filter{visible.contains($0.id)}
            if !matching.isEmpty {
                let ids=Set(session.entries.map(\.id))
                let actions=saveGroupActions(resultDateKey(game.id,owner.id,session.id),ids:ids,eligible:ids,queueEnabled:!model.busy)
                DisclosureGroup(isExpanded:groupExpansion(resultDateKey(game.id,owner.id,session.id))) {
                    Button("Encrypt all (\(ids.count))"){handoff=HandoffDraft(operation:.encrypt,scopedIDs:ids)}
                        .buttonStyle(.borderless).disabled(model.busy)
                    Button {model.exportDatedWorkspaces(session.entries.map(\.id),name:game.title+" - "+(session.date?.formatted(date:.abbreviated,time:.standard) ?? "Unknown date"))} label:{
                        Label("Export all",systemImage:"square.and.arrow.up.on.square")
                    }.buttonStyle(.borderless).disabled(model.busy || model.publishingFiles)
                    ForEach(matching){item in completedSaveRow(item)}
                } label:{
                    VStack(alignment:.leading,spacing:3) {
                        if let date=session.date {Text(date.formatted(date:.abbreviated,time:.standard)).garlicFont(.subheadline,weight:.semibold)}
                        else {Text("Decryption date unavailable").garlicFont(.subheadline,weight:.semibold)}
                        (session.entries.count==1 ? Text("1 save") : Text("\(session.entries.count) saves")).garlicFont(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth:.infinity,alignment:.leading)
                    .contentShape(Rectangle())
                    .contextMenu {
                        Button {
                            handoff=HandoffDraft(operation:.encrypt,scopedIDs:ids)
                        } label:{
                            Label("Encrypt all (\(ids.count))",systemImage:"lock")
                        }.disabled(!actions.canQueue)
                        dateDeleteAction(ids,date:session.date,scope:model.localized("Decrypted results & Account IDs"),enabled:actions.canDelete)
                    }
                    .id(actions)
                }
            }
        }
    }
    private func processedDateKey(_ game:String,_ session:String)->String {
        "result:"+model.operation.rawValue+":"+game+":date:"+session
    }
    @ViewBuilder private func datedProcessedRows(_ group:SaveGameGroup<Item>,all:[Item])->some View {
        let visible=Set(group.entries.map(\.id))
        ForEach(resultDateGroups(all)){session in
            let matching=session.entries.filter{visible.contains($0.id)}
            if !matching.isEmpty {
                let ids=Set(session.entries.map(\.id))
                let actions=saveGroupActions(processedDateKey(group.id,session.id),ids:ids)
                DisclosureGroup(isExpanded:groupExpansion(processedDateKey(group.id,session.id))) {
                    ForEach(matching){item in completedSaveRow(item)}
                } label:{
                    VStack(alignment:.leading,spacing:3) {
                        if let date=session.date {Text(date.formatted(date:.abbreviated,time:.standard)).garlicFont(.subheadline,weight:.semibold)}
                        else {Text("Save date unavailable").garlicFont(.subheadline,weight:.semibold)}
                        (session.entries.count==1 ? Text("1 save") : Text("\(session.entries.count) saves")).garlicFont(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                    .contextMenu {
                        dateDeleteAction(ids,date:session.date,scope:model.localized("Completed results"),enabled:actions.canDelete)
                    }
                    .id(actions)
                }
            }
        }
    }
    @ViewBuilder private var completedGameGroups:some View {
        let groups=resultGameGroups(search:saveGameSearch)
        let scope=model.operation.rawValue.capitalized+" results"
        let prefix="result:"+model.operation.rawValue+":"
        if groups.isEmpty && !saveGameSearch.isEmpty {
            Text("No matching completed saves.").garlicFont(.caption).foregroundStyle(.secondary)
        }
        let all=Dictionary(uniqueKeysWithValues:resultGameGroups(search:"").map{($0.id,$0.entries)})
        if !groups.isEmpty {groupControls(groups.flatMap{group in
            [prefix+group.id]+(model.operation == .decrypt ? resultExpansionKeys(group.id,entries:all[group.id] ?? group.entries) : resultDateGroups(all[group.id] ?? group.entries).map{processedDateKey(group.id,$0.id)})
        })}
        ForEach(groups){group in
            let ids=Set((all[group.id] ?? group.entries).map(\.id))
            let actions=saveGroupActions(prefix+group.id,ids:ids)
            DisclosureGroup(isExpanded:groupExpansion(prefix+group.id)) {
                if model.operation == .decrypt {datedDecryptedRows(group,all:all[group.id] ?? group.entries)}
                else {datedProcessedRows(group,all:all[group.id] ?? group.entries)}
            } label:{
                gameGroupLabel(group.title,id:group.id,count:group.entries.count)
                    .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                    .contextMenu {
                        Button(role:.destructive) {
                            let ids=Set(resultGameGroups(search:"").first(where:{$0.id==group.id})?.entries.map(\.id) ?? [])
                            requestGroupDeletion(ids,title:group.title,scope:scope)
                        } label:{Label("Delete all saves in this group",systemImage:"trash")}
                        .disabled(!actions.canDelete)
                    }
                    .id(actions)
            }
        }
    }
    private func completedSaveRow(_ item:Item)->some View {
    VStack(alignment:.leading,spacing:5) {
        Text(item.filename)
        if item.directUploadImport == true {Text("Imported encrypted save").garlicFont(.caption).foregroundStyle(.secondary)}
        if let url = model.resultURL(item) { ShareLink(item:url) { Label("Export ZIP",systemImage:"square.and.arrow.up") } }
        if item.operation == .decrypt && item.phase == "done" { ownerDetails(item) }
        if item.phase == "done" {
            Button(role:.destructive){saveDeletion=SaveDeletionRequest(ids:[item.id],groupTitle:nil,scope:nil)} label:{Label("Delete local save",systemImage:"trash")}.buttonStyle(.borderless).disabled(!model.canDeleteSave(item.id))
            let linked=model.linkedSaveIDs(item.id).count
            if linked>0 {Text("Includes \(linked) linked result(s) if deleted.").garlicFont(.caption).foregroundStyle(.secondary)}
            if item.operation != .decrypt {Button("Upload to PS5") {showUpload=true}.buttonStyle(.borderless).disabled(!model.canDownload)}
            if item.operation == .decrypt {
                Button("Encrypt this save") { handoff = HandoffDraft(operation:.encrypt,initial:item.id) }.buttonStyle(.borderless).disabled(model.busy)
            } else if item.operation == .encrypt {
                if item.targetTitleID != nil {
                    Label("ReRegion complete. Remember to resign if needed before uploading.",systemImage:"exclamationmark.circle").garlicFont(.caption).foregroundStyle(.orange)
                }
                Button("Resign encrypted save") { handoff = HandoffDraft(operation:.resign,initial:item.id) }.buttonStyle(.borderless).disabled(model.busy)
            }
        }
    }
    .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
    .contextMenu {individualDeleteAction(item.id)}
    }
    private var saves: some View {
        List {
            Group {
            if model.officialHostedQueue && !model.useLocalWorker && (!model.hasVerifiedPriority || updates.previewsNonPriority) {
                Section {FreeQueueNotice(model:model)}
            }
            Section("Save operations") {
                Picker("Operation",selection:$model.operation) {
                    ForEach(GarlicCore.Operation.allCases,id:\.self) { Text(LocalizedStringKey($0.rawValue.capitalized)).tag($0) }
                }.pickerStyle(.segmented).disabled(model.busy)
                if model.operation != .decrypt {
                    Picker(selection:Binding<UUID?>(get:{ model.psnAccounts.selectedID },set:{ model.selectAccount($0) })) {
                        Text("Enter manually").tag(nil as UUID?)
                        ForEach(model.psnAccounts.accounts) { account in
                            Text(model.privacyAccountName(account,enabled:privacyMode)).tag(Optional(account.id))
                        }
                    } label: {
                        VStack(alignment:.leading,spacing:3) {
                            Text("Target account")
                            if let saved=model.psnAccounts.selected {
                                Text(privacyMode ? model.localized("Hidden in Privacy mode") : saved.accountID)
                                    .font(.system(.caption,design:.monospaced)).foregroundStyle(.secondary)
                            }
                        }
                    }.disabled(model.busy)
                    if model.psnAccounts.selected == nil {
                        PrivacyTextField("16-character Account ID",text:limitedAccountIDBinding($model.account)).textInputAutocapitalization(.never).autocorrectionDisabled().focused($accountFocused).disabled(model.busy)
                        if let reverse = AccountID.reversed(model.account.trimmingCharacters(in:.whitespacesAndNewlines)) {
                            Text((privacyMode ? model.localized("Hidden in Privacy mode") : model.localized("Byte-reversed")+" · "+reverse)).garlicFont(.caption).textSelection(.enabled)
                        }
                    }
                    Button("Manage saved accounts") { openSettings(.accounts) }
                    if let error = model.accountsError { Text((privacyMode ? model.localized("Hidden in Privacy mode") : model.localized(error))).garlicFont(.caption).foregroundStyle(.orange) }
                    if model.currentBatch(model.operation).contains(where:{$0.phase != "done"}) {
                        Text("Changing the selection does not change the queued jobs.").garlicFont(.caption).foregroundStyle(.secondary)
                    }
                }
                if model.operation == .decrypt {
                    Menu {
                        ForEach(model.workspaceGroups,id:\.self){group in Button(group){model.exportGameWorkspace(group)}}
                        Button("Choose folder in Files"){openImport(.export)}
                    } label: {Label("Export Decrypted Game ZIP",systemImage:"archivebox")}
                    .disabled(model.busy || model.publishingFiles)
                    Text(LocalizedStringKey(DeviceCopy.text("Exports all decrypted slots to Files → GarlicTransfer → Exports. Import this ZIP under Encrypt, not Decrypt. Limit 1 GiB."))).garlicFont(.caption).foregroundStyle(.secondary)
                    if model.exportingWorkspace {ProgressView("Creating ZIP…")}
                    if !model.workspaceStatus.isEmpty {Text(model.localized(privacyMode ? "Hidden in Privacy mode" : model.workspaceStatus)).garlicFont(.caption).textSelection(.enabled)}
                    if let url=model.workspaceExport {ShareLink(item:url){Label("Share Save ZIP",systemImage:"square.and.arrow.up")}}
                }
            }
            Section("Import") {
                Button {openImport(.files)} label: { Label("Import files",systemImage:"folder.badge.plus") }.disabled(model.busy)
                if model.operation != .decrypt && model.items.contains(where:{$0.phase=="done" && ($0.operation == .encrypt || $0.operation == .resign) && model.resultURL($0) != nil}) {
                    Button {handoff=HandoffDraft(operation:.decrypt)} label:{Label("Decrypt encrypted saves",systemImage:"lock.open")}
                        .disabled(!model.canManageSaves)
                }
                if model.operation == .encrypt && model.folderImportEnabled {
                    Button {openImport(.workspace)} label:{Label("Import save folder",systemImage:"folder")}
                        .disabled(model.busy)
                }
                if model.operation != .decrypt {
                    Button {openLocalZIPs()} label:{Label("Import local ZIPs",systemImage:"archivebox")}.disabled(model.busy)
                }
                if model.operation == .encrypt && model.items.contains(where:{$0.phase=="done" && $0.operation == .decrypt}) {
                    Button("Encrypt decrypted saves") { handoff = HandoffDraft(operation:.encrypt) }.disabled(model.busy)
                }
                if model.operation == .resign && (!model.downloadedFiles.isEmpty || model.items.contains(where:{$0.phase=="done" && ($0.operation == .encrypt || $0.operation == .resign)})) {
                    Button("Resign encrypted saves") { handoff = HandoffDraft(operation:.resign) }.disabled(model.busy)
                }
            }
            let pendingCount=model.currentBatch(model.operation).filter{$0.phase != "done"}.count
            Section {
                Text(model.displayStatus(model.queueDisplayStatus,privateMode:privacyMode)).garlicFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if model.operation == .decrypt && model.queueAddFailureCount>0 {
                    Text(model.localized(model.queueAddFailureMessage)).garlicFont(.caption).foregroundStyle(.red)
                }
                if pendingCount>0 {
                    Label("\(pendingCount) save(s) queued",systemImage:"tray.full").garlicFont(.caption).foregroundStyle(accent)
                    Button("Start / resume queue") { model.runQueue(model.operation) }.tint(buttonColor).disabled(model.busy || !model.backendReady)
                }
                if model.busy { Button("Pause",role:.cancel) {model.cancel()} }
            }
            if !model.pendingQueue(model.operation).isEmpty {
                Section("Queued files") {
                    queueClearButton
                    ForEach(model.queueDisplayGroups(model.operation)) {group in
                        let item=group.leader
                        let members=group.members
                        if members.count>1 && model.operation != .decrypt {
                            imageBatchRow(group)
                        } else if members.count>1 {
                            DisclosureGroup {
                                ForEach(members){member in
                                    Text(member.filename).garlicFont(.subheadline).lineLimit(2)
                                }
                                queueRemoveButton(item)
                            } label:{
                                VStack(alignment:.leading,spacing:5) {
                                    Text(item.filename.components(separatedBy:" / ").first ?? item.filename).garlicFont(.headline)
                                    Text("\(members.count) saves · 1 server job").garlicFont(.caption).foregroundStyle(.secondary)
                                    Text(model.localized(model.queueMessage(item,privateMode:privacyMode))).garlicFont(.caption).foregroundStyle(item.phase == "failed" ? Color.red : Color.secondary)
                                }
                                .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                                .contextMenu {queueBatchMenu(item)}
                            }
                        } else {
                            VStack(alignment:.leading,spacing:5) {
                                Text(item.filename).lineLimit(2)
                                Text(model.localized(model.queueMessage(item,privateMode:privacyMode))).garlicFont(.caption).foregroundStyle(item.phase == "failed" ? Color.red : Color.secondary)
                                queueRemoveButton(item)
                            }
                            .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                            .contextMenu {queueBatchMenu(item)}
                        }
                    }
                }
            }
            if !model.savedRevokedInputs.isEmpty {
                Section("Saved inputs from cleared jobs") {
                    Text("These saves were kept when authorization was revoked. Check the GarlicSaves dashboard before requeuing. Old server jobs may still exist.").garlicFont(.caption).foregroundStyle(.secondary)
                    ForEach(model.savedRevokedInputs){item in
                        VStack(alignment:.leading,spacing:6) {
                            Text(item.filename).garlicFont(.subheadline)
                            ShareLink(item:model.savedInputURL(item)){Label("Export original",systemImage:"square.and.arrow.up")}.buttonStyle(.borderless)
                            Button("Queue saved input"){model.queueSavedInput(item.id)}.buttonStyle(.borderless).disabled(model.busy || !model.backendReady)
                            Button(role:.destructive){saveDeletion=SaveDeletionRequest(ids:[item.id],groupTitle:nil,scope:nil)} label:{Label("Delete local save",systemImage:"trash")}.buttonStyle(.borderless).disabled(!model.canDeleteSave(item.id))
                        }
                        .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                        .contextMenu {individualDeleteAction(item.id)}
                    }
                }
            }
            if model.operation == .decrypt && !model.downloadedFiles.isEmpty {
                downloadedGameSection
            }
            Section(LocalizedStringKey(model.operation == .decrypt ? "Decrypted results & Account IDs" : "Completed results")) {
                if !model.items.contains(where:{$0.phase=="done" && $0.operation==model.operation}) { Text("No completed results for this operation yet.").foregroundStyle(.secondary) }
                if !model.exportResults(model.operation).isEmpty {
                    ShareLink(items:model.exportResults(model.operation)) {Label("Export all results",systemImage:"square.and.arrow.up.on.square")}
                    if model.operation != .decrypt {Button("Upload to PS5") {showUpload=true}.disabled(!model.canDownload)}
                }
                if model.operation == .decrypt && model.items.contains(where:{$0.phase=="done" && $0.operation == .decrypt}) {
                    Button("Encrypt decrypted saves") { handoff = HandoffDraft(operation:.encrypt) }.disabled(model.busy)
                }
                completedGameGroups
            }
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
        }.modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)).navigationTitle("Saves")
        .searchable(text:$saveGameSearch,placement:.navigationBarDrawer(displayMode:.always),prompt:Text("Search saved games or files"))
        .modifier(saveDeletionConfirmation(for:.saves))
    }
    @ViewBuilder private var queueClearButton:some View {
        let ids=model.removableQueueIDs(model.operation)
        if !ids.isEmpty {
            Button(role:.destructive){queueRemovalIDs=ids} label:{
                Label("Clear pending queue (\(ids.count))",systemImage:"trash")
            }
        }
    }
    private func imageBatchRow(_ group:Model.QueueDisplayGroup)->some View {
        DisclosureGroup {
            ForEach(group.members){member in
                activityFileRow(member)
            }
            queueRemoveButton(group.leader)
        } label:{
            VStack(alignment:.leading,spacing:5) {
                let titles=Set(group.members.compactMap { member -> String? in
                    let parts=member.filename.components(separatedBy:" / ")
                    return parts.count>1 ? parts.first : nil
                })
                if titles.count==1,let title=titles.first,group.members.allSatisfy({$0.filename.hasPrefix(title+" / ")}) {
                    Text(title).garlicFont(.headline)
                } else {
                    Text(LocalizedStringKey(group.leader.operation == .decrypt ? "Decrypt batch" : (group.leader.operation == .resign ? "Resign batch" : "Encrypt batch"))).garlicFont(.headline)
                }
                if group.leader.job != nil {
                    Text("\(group.members.count) saves · 1 server job").garlicFont(.caption).foregroundStyle(.secondary)
                } else {
                    Text("\(group.members.count) saves").garlicFont(.caption).foregroundStyle(.secondary)
                }
                let done=group.members.filter{$0.phase=="done"}.count
                ProgressView(value:Double(done),total:Double(group.members.count)).tint(.green)
                Text("\(done) of \(group.members.count) completed").garlicFont(.caption).foregroundStyle(.secondary)
                if group.members.contains(where:{$0.phase=="failed"}) {
                    Text("Failed").garlicFont(.caption).foregroundStyle(.red)
                } else if group.members.contains(where:{QueueRecovery.isUnconfirmed(phase:$0.phase,hasJob:$0.job != nil)}) {
                    Text(model.localized(model.busy ? model.queueMessage(group.leader,privateMode:privacyMode) : "Submission unconfirmed")).garlicFont(.caption).foregroundStyle(.secondary)
                } else if done<group.members.count {
                    Text(model.localized(model.queueMessage(group.leader,privateMode:privacyMode))).garlicFont(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
            .contextMenu {if group.leader.phase != "done" {queueBatchMenu(group.leader)}}
        }
    }
    @ViewBuilder private func queueBatchMenu(_ item:Item)->some View {
        let isBatch=model.remoteBatchMembers(item).count>1
        if model.canRetryFailedBatch(item) {
            Button {retryQueueID=item.id} label:{Label(LocalizedStringKey(model.retryUnavailableJob(item.id) ? "Requeue unavailable job" : (model.retryUsesSingleEncryption(item.id) ? "Retry individually" : (isBatch ? "Retry batch" : "Retry save"))),systemImage:"arrow.clockwise")}
        }
        if item.remoteJobUnavailable==true || QueueRecovery.isUnconfirmed(phase:item.phase,hasJob:item.job != nil) {
            Link(destination:model.workerDashboard){Label("Check GarlicSaves dashboard",systemImage:"safari")}
        }
        if model.canCancelQueueBatch(item) {
            Button(role:.destructive){cancelQueueID=item.id} label:{Label("Cancel batch locally",systemImage:"xmark.circle")}
        }
        if model.canRemoveQueueItem(item) {
            Button(role:.destructive){queueRemovalIDs=model.queueRemovalGroup(item)} label:{
                Label(LocalizedStringKey(isBatch ? "Delete batch" : "Remove from queue"),systemImage:"trash")
            }
        }
    }
    @ViewBuilder private func queueRemoveButton(_ item:Item)->some View {
        if item.phase != "done" {
            if model.canRetryFailedBatch(item) {
                Button(LocalizedStringKey(model.retryQueueLabel(item.id))){retryQueueID=item.id}.buttonStyle(.borderless)
                if model.retryUnavailableJob(item.id) {Link("Check GarlicSaves dashboard",destination:model.workerDashboard)}
            } else if !model.busy && QueueRecovery.isUnconfirmed(phase:item.phase,hasJob:item.job != nil) {
                Text("Upload interrupted. Check the dashboard before removing this batch.").garlicFont(.caption).foregroundStyle(.secondary)
                Link("Check GarlicSaves dashboard",destination:model.workerDashboard)
            } else if item.phase=="local-interrupted" && !model.busy {
                Text("Local job stopped. Start / resume to run it again from the original input. No remote job exists.").garlicFont(.caption).foregroundStyle(.secondary)
            } else if item.job != nil && item.phase != "failed" && !model.busy {
                Text("Tap Start / resume queue to recover the accepted job.").garlicFont(.caption).foregroundStyle(.secondary)
            }
            if model.canCancelQueueBatch(item) {
                Button(role:.destructive){cancelQueueID=item.id} label:{Label("Cancel batch locally",systemImage:"xmark.circle")}.buttonStyle(.borderless)
            }
            if model.canRemoveQueueItem(item) {
                Button(role:.destructive){queueRemovalIDs=model.queueRemovalGroup(item)} label:{
                    Label("Remove from queue",systemImage:"minus.circle")
                }.buttonStyle(.borderless)
            }
        }
    }
    private func saveDeletionConfirmation(for page:MobileTab)->SaveDeletionConfirmationModifier {
        SaveDeletionConfirmationModifier(model:model,request:$saveDeletion,active:tab==page)
    }
    private struct SaveDeletionConfirmationModifier:ViewModifier {
        @ObservedObject var model:Model
        @Binding var request:SaveDeletionRequest?
        let active:Bool
        func body(content:Content)->some View {
            content.confirmationDialog(request?.groupTitle.map{"Delete all saves in \($0)?"} ?? "Delete local save?",
                isPresented:Binding(get:{active && request != nil},set:{if active && !$0 {request=nil}}),titleVisibility:.visible,presenting:request) { chosen in
                Button(chosen.groupTitle == nil ? "Delete save and linked results" : "Delete all \(chosen.ids.count) saves and linked results",role:.destructive){
                    request=nil
                    Task{await model.deleteLocalSaves(chosen.ids)}
                }.disabled(!model.canManageSaves || !chosen.ids.isSubset(of:model.deletableSaveIDs))
                Button("Cancel",role:.cancel){request=nil}
            } message:{ chosen in
                Text((chosen.scope.map{"\($0) · all \(chosen.ids.count) saves in this group, including any hidden by search. "} ?? "")+model.deletionDescription(chosen.ids))
            }
        }
    }
    private var activity: some View {
        List {
            Group {
            if model.officialHostedQueue && !model.useLocalWorker && (!model.hasVerifiedPriority || updates.previewsNonPriority) {
                Section {FreeQueueNotice(model:model)}
            }
            Section("Processing queue") {
                Text(model.displayStatus(model.queueDisplayStatus,privateMode:privacyMode)).garlicFont(.callout).textSelection(.enabled)
                ForEach(Array(model.visibleHostedQueuePositions.enumerated()),id:\.offset) { entry in
                    Label(model.localized(entry.element),systemImage:"clock").garlicFont(.subheadline).foregroundStyle(.secondary)
                }
                if model.operation == .decrypt && model.queueAddFailureCount>0 {
                    Text(model.localized(model.queueAddFailureMessage)).garlicFont(.caption).foregroundStyle(.red)
                }
                Picker("Process",selection:$model.operation) {
                    ForEach(GarlicCore.Operation.allCases,id:\.self) {Text(LocalizedStringKey($0.rawValue.capitalized)).tag($0)}
                }.pickerStyle(.segmented).disabled(model.busy)
                if progress.total>0 {
                    ProgressView(value:Double(progress.done),total:Double(progress.total)).tint(.green)
                    Text("\(progress.done) of \(progress.total) in current batch").garlicFont(.caption)
                }
                if !model.pendingQueue(model.operation).isEmpty {
                    Button("Start / resume queue") { model.runQueue() }.tint(buttonColor).disabled(model.busy || !model.backendReady)
                }
                NavigationLink("View full activity log") {ReportLogView(model:model)}
                if model.busy { Button("Pause",role:.cancel) { model.cancel() } }
            }
            activityBatchSection
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
        }.modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)).navigationTitle("Activity")
        .modifier(saveDeletionConfirmation(for:.activity))
    }
    @ViewBuilder private var activityBatchSection:some View {
        let batch=model.activityBatch(model.operation)
        let complete=model.batchProgress(model.operation).isComplete && model.runningOperation != model.operation
        if !batch.isEmpty {
            Section(LocalizedStringKey(complete ? "Last completed batch" : "Files")) {
                if complete {
                    Button {
                        model.dismissCompletedActivityBatch(model.operation)
                        selectedExportIDs=[]
                    } label:{
                        Label("Clear completed batch",systemImage:"xmark.circle")
                    }
                    .disabled(model.busy)
                    .accessibilityHint(Text("Keeps original saves and completed results."))
                } else {
                    queueClearButton
                }
                if model.operation != .decrypt && (batch.contains{$0.phase == "done" && model.resultURL($0) != nil} || !model.completedBatchExportStatus.isEmpty || model.completedBatchExport != nil) {completedImageExportControls}
                ForEach(model.imageBatchDisplayGroups(batch)) {group in
                    if group.members.count>1 {imageBatchRow(group)}
                    else {activityFileRow(group.leader)}
                }
            }
        }
    }
    private var completedImageExportControls:some View {
        let completed=model.currentBatch(model.operation).filter{$0.phase=="done" && model.resultURL($0) != nil}
        let ids=Set(completed.map(\.id))
        let selected=selectedExportIDs.intersection(ids)
        return VStack(alignment:.leading,spacing:8){
            if !completed.isEmpty {
                Button{model.exportCompletedImages(ids,operation:model.operation)}label:{
                    Label("Export completed saves as one ZIP (\(completed.count))",systemImage:"archivebox")
                }.disabled(model.busy)
                if completed.count>1 {
                    DisclosureGroup("Choose saves to export"){
                        Button(selected==ids ? "Deselect all" : "Select all"){
                            selectedExportIDs=selected==ids ? [] : ids
                        }.disabled(model.busy)
                        ForEach(completed){item in
                            Button{
                                if selectedExportIDs.contains(item.id){selectedExportIDs.remove(item.id)}
                                else{selectedExportIDs.insert(item.id)}
                            }label:{
                                Label(item.filename,systemImage:selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                            }.disabled(model.busy)
                        }
                        Button("Export selected (\(selected.count))"){model.exportCompletedImages(selected,operation:model.operation)}
                            .disabled(model.busy || selected.isEmpty)
                    }
                }
                Text("One ZIP containing the original encrypted image filenames (up to 1 GiB). Individual exports remain available.").garlicFont(.caption).foregroundStyle(.secondary)
            }
            if !model.completedBatchExportStatus.isEmpty {
                Text(model.displayStatus(model.completedBatchExportStatus,privateMode:privacyMode)).garlicFont(.caption)
            }
            if let zip=model.completedBatchExport {
                ShareLink(item:zip){Label("Share combined ZIP",systemImage:"square.and.arrow.up")}
            }
        }
    }
    private func activityFileRow(_ item:Item)->some View {
                    VStack(alignment:.leading,spacing:6) {
                        Label(item.filename,systemImage:item.phase == "done" ? "checkmark.circle.fill" : "clock").lineLimit(2)
                        Text("\(model.localized(item.operation.rawValue.capitalized)) · \(model.localized(model.queueMessage(item,privateMode:privacyMode)))").garlicFont(.caption).foregroundStyle(.secondary)
                        if let url = model.resultURL(item) { ShareLink(item:url) { Label("Export ZIP",systemImage:"square.and.arrow.up") } }
                        if item.operation == .decrypt && item.phase == "done" { ownerDetails(item) }
                        if item.phase == "done" {
                            if item.operation == .decrypt {
                                Button("Encrypt this save") { handoff = HandoffDraft(operation:.encrypt,initial:item.id) }.buttonStyle(.borderless).disabled(model.busy)
                            } else if item.operation == .encrypt {
                                if item.targetTitleID != nil {
                                    Label("ReRegion complete. Remember to resign if needed before uploading.",systemImage:"exclamationmark.circle").garlicFont(.caption).foregroundStyle(.orange)
                                }
                                Button("Resign encrypted save") { handoff = HandoffDraft(operation:.resign,initial:item.id) }.buttonStyle(.borderless).disabled(model.busy)
                            }
                        }
                    }
                    .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                    .contextMenu {
                        if item.phase == "done" {individualDeleteAction(item.id)}
                        else {queueBatchMenu(item)}
                    }
    }
    @ViewBuilder private func ownerDetails(_ item: Item) -> some View {
        if let id = item.ownerID {
            Text("Account ID").garlicFont(.caption).foregroundStyle(.secondary)
            Text((privacyMode ? model.localized("Hidden in Privacy mode") : id)).font(.system(.subheadline,design:.monospaced)).textSelection(.enabled)
            if let existing = model.psnAccounts.accounts.first(where: { $0.accountID == id }) {
                Label("Saved as \(model.privacyAccountName(existing,enabled:privacyMode))",systemImage:"checkmark.circle.fill").garlicFont(.caption).foregroundStyle(.green)
            } else {
                Button {
                    accountEditor = AccountDraft(name:"",accountID:id)
                } label: { Label("Add to profile",systemImage:"person.crop.circle.badge.plus") }
                    .disabled(model.busy)
            }
        } else {
            Text(model.localized(privacyMode ? "Account details hidden" : item.ownerError ?? "Account ID has not been inspected.")).garlicFont(.caption).foregroundStyle(.secondary)
            Button("Read Account ID") { model.inspectOwner(item.id) }.disabled(model.busy)
        }
    }
    private func openSettings(_ page:SettingsPage) {
        settingsPath=[page]
        tab = .settings
    }
    private func settingsHeader(_ title:String)->some View {
        Text(LocalizedStringKey(title)).garlicFont(.headline,weight:.semibold).foregroundStyle(Color(uiColor:.label)).textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }
    private var settingsVersionColor:Color {updates.installedVersionColor}
    private func settingsRow(_ title:String,symbol:String,detail:String?=nil,detailColor:Color = .secondary,external:Bool=false,detailFont:Font = .caption)->some View {
        HStack(spacing:10) {
            Image(systemName:symbol).font(.system(size:19,weight:.medium)).foregroundStyle(accent)
                .frame(width:26).accessibilityHidden(true)
            Text(LocalizedStringKey(title)).garlicFont(.subheadline).foregroundStyle(external ? accent : Color.primary)
                .frame(maxWidth:.infinity,alignment:.leading)
            if let detail {
                Text(detail).font(detailFont).foregroundStyle(detailColor)
                    .multilineTextAlignment(.trailing)
            }
        }.accessibilityElement(children:.combine)
    }
    private var centerSupportOffer:Bool { UIDevice.current.userInterfaceIdiom == .pad }
    private func supporterBenefit(_ title:String,detail:String,symbol:String)->some View {
        HStack(alignment:.center,spacing:12) {
            Image(systemName:symbol).font(.system(size:24,weight:.semibold))
                .foregroundStyle(accent).frame(width:34).accessibilityHidden(true)
            VStack(alignment:centerSupportOffer ? .center : .leading,spacing:2) {
                Text(LocalizedStringKey(title)).garlicFont(.subheadline,weight:.semibold)
                Text(LocalizedStringKey(detail)).garlicFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }.multilineTextAlignment(centerSupportOffer ? .center : .leading)
            if centerSupportOffer {
                Color.clear.frame(width:34,height:1).accessibilityHidden(true)
            } else {
                Spacer(minLength:0)
            }
        }.frame(maxWidth:.infinity,alignment:centerSupportOffer ? .center : .leading)
            .accessibilityElement(children:.combine)
    }
    @ViewBuilder private var supportSettingsCard:some View {
        if !model.officialHostedQueue || updates.previewsNonPriority {
            supportOfferCard
        } else if let preview=updates.supporterPreviewMembership {
            SupporterMembershipCard(membership:preview,accent:accent,dashboard:model.workerDashboard,preview:true)
        } else if model.garlicSavesAuthorizationState == .missing || model.garlicSavesAuthorizationState == .rejected {
            supportOfferCard
        } else if model.garlicSavesAuthorizationState == .verified,let account=model.garlicSavesAccount,let membership=account.membership() {
            SupporterMembershipCard(membership:membership,accent:accent,dashboard:model.workerDashboard,preview:false,username:privacyMode ? nil : account.username)
        } else if model.garlicSavesAuthorizationState == .checking || model.garlicSavesAuthorizationState == .unavailable {
            VStack(spacing:12) {
                Image(systemName:"heart").garlicFont(.title).foregroundStyle(accent)
                Text("GarlicSaves support").garlicFont(.headline)
                if model.garlicSavesAuthorizationState == .checking {ProgressView("Checking account…")}
                else {
                    Text("Supporter status unavailable.").garlicFont(.caption).foregroundStyle(.secondary)
                    Button("Refresh supporter status"){Task{await model.refreshAccountStatus(force:true)}}
                }
                Link("GarlicSaves dashboard",destination:model.workerDashboard).garlicFont(.subheadline)
            }.frame(maxWidth:.infinity).padding(.vertical,9)
        } else {
            supportOfferCard
        }
    }
    private var supportOfferCard:some View {
        VStack(spacing:13) {
            Image(systemName:"heart").font(.system(size:33,weight:.semibold))
                .foregroundStyle(.pink).accessibilityHidden(true)
            Text("Support GarlicSaves").garlicFont(.title2,weight:.bold).multilineTextAlignment(.center)
            VStack(alignment:centerSupportOffer ? .center : .leading,spacing:11) {
                supporterBenefit("Priority Queue",detail:"Get priority job processing.",symbol:"bolt.fill")
                supporterBenefit("Faster Decryption & Encryption",detail:"Spend less time waiting for saves.",symbol:"timer")
                supporterBenefit("Priority access",detail:"Service capacity and limits may vary.",symbol:"infinity")
            }.frame(maxWidth:.infinity,alignment:centerSupportOffer ? .center : .leading)
            Divider()
            ViewThatFits(in:.horizontal) {
                HStack(alignment:.top,spacing:14) {
                    VStack(alignment:centerSupportOffer ? .center : .leading,spacing:3) {
                        Text("One-time").garlicFont(.caption,weight:.medium).foregroundStyle(.secondary)
                        Text("$5 for 30 days").garlicFont(.subheadline,weight:.semibold).fixedSize()
                        Text("No automatic renewal").garlicFont(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth:.infinity,alignment:centerSupportOffer ? .center : .leading)
                    Divider()
                    VStack(alignment:centerSupportOffer ? .center : .leading,spacing:3) {
                        Text("Monthly").garlicFont(.caption,weight:.medium).foregroundStyle(.secondary)
                        Text("$5 per month").garlicFont(.subheadline,weight:.semibold).fixedSize()
                        Text("Auto-renews, cancel anytime").garlicFont(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth:.infinity,alignment:centerSupportOffer ? .center : .leading)
                }.fixedSize(horizontal:false,vertical:true)
                VStack(alignment:centerSupportOffer ? .center : .leading,spacing:6) {
                    Text("One-time: $5 for 30 days").garlicFont(.subheadline,weight:.semibold)
                    Text("No automatic renewal").garlicFont(.caption).foregroundStyle(.secondary)
                    Text("Monthly: $5 per month").garlicFont(.subheadline,weight:.semibold)
                    Text("Auto-renews, cancel anytime").garlicFont(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth:.infinity,alignment:centerSupportOffer ? .center : .leading)
            }.multilineTextAlignment(centerSupportOffer ? .center : .leading)
            Link(destination:URL(string:"https://garlicsaves.com/donate/priority")!) {
                Text("Get Priority").garlicFont(.subheadline,weight:.semibold)
                    .frame(maxWidth:.infinity).frame(minHeight:32)
            }.buttonStyle(.borderedProminent).tint(buttonColor).controlSize(.small).buttonBorderShape(.roundedRectangle(radius:10))
            Text("Check GarlicSaves for current pricing, renewal and refund terms.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Link("Already a supporter? View your GarlicSaves dashboard",destination:OnlineNetworkSettings.defaultOrigin.appendingPathComponent("dashboard"))
                .garlicFont(.caption).multilineTextAlignment(.center)
        }.frame(maxWidth:.infinity).padding(.vertical,9)
    }
    @State private var showFeedbackOptions=false
    @State private var showBugReport=false
    private func openFeedback(bug:Bool) {
        let backend = model.useLocalWorker ? "Local JB Worker (Experimental)" : (model.officialHostedQueue ? "GarlicSaves" : "Custom server")
        let url = FeedbackReport.issueURL(bug:bug,backend:backend,proxyEnabled:!model.proxyAddress.isEmpty)
        if let url {openURL(url)}
    }
    private var settings: some View {
        List {
            Section {
                supportSettingsCard
                    .listRowInsets(EdgeInsets(top:14,leading:20,bottom:14,trailing:20)).listRowBackground(usesCustomSurfaces ? surface : nil)
            }
            Section {
                NavigationLink(value:SettingsPage.support) {
                    settingsRow("Support the project",symbol:"heart")
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
                NavigationLink(value:SettingsPage.updates) {
                    settingsRow("Check for Updates",symbol:"arrow.triangle.2.circlepath",detail:AppBuild.installed?.version ?? model.localized("Unknown version"),detailColor:settingsVersionColor,detailFont:.subheadline.weight(.medium))
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
                Button {showFeedbackOptions=true} label: {
                    settingsRow("Submit Feedback",symbol:"bubble.left.and.exclamationmark.bubble.right",external:true)
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
            } footer: {
                Text("Report bugs or suggest improvements on GitHub. Review your report before posting and never include private account or save data.")
            }
            Section {
                Toggle(isOn:$privacyMode) {
                    settingsRow("Privacy Mode",symbol:"eye.slash")
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
                NavigationLink(value:SettingsPage.legal) {
                    settingsRow("Legal & Privacy",symbol:"doc.text")
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
            }
            Section {
                NavigationLink(value:SettingsPage.garlicSaves) {
                    settingsRow("Oracle / GarlicSaves",symbol:"checkmark.shield",detail:model.localized(model.useLocalWorker == model.useLocalTransferOracle ? (model.useLocalWorker ? "Local" : (model.garlicSavesAuthorizationState == .verified ? "Remote" : model.garlicSavesAuthorizationLabel)) : "Mixed"),detailColor:model.oracleSettingsStatusVerified ? .green : .orange)
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
                NavigationLink(value:SettingsPage.accounts) {
                    settingsRow("PSN Accounts",symbol:"person.crop.circle")
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
            } header: {settingsHeader("Accounts")}
            Section {
                NavigationLink(value:SettingsPage.appearance) {
                    settingsRow("Appearance",symbol:"paintbrush")
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
                NavigationLink(value:SettingsPage.network) {
                    settingsRow("Networking",symbol:"network")
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
                NavigationLink(value:SettingsPage.diagnostics) {
                    settingsRow("Diagnostics",symbol:"stethoscope")
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
                NavigationLink(value:SettingsPage.language) {
                    settingsRow("Language",symbol:"globe")
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
                NavigationLink(value:SettingsPage.background) {
                    settingsRow("Background Work",symbol:"clock.arrow.circlepath")
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
                NavigationLink(value:SettingsPage.experimental) {
                    settingsRow("Experimental Features",symbol:"flask",detail:updates.developerAccessGranted ? model.localized("Developer mode open") : nil,detailColor:.green)
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
            } header: {settingsHeader("Features")}
            Section {
                NavigationLink(value:SettingsPage.files) {
                    settingsRow("Files & Storage",symbol:"folder")
                }.listRowBackground(usesCustomSurfaces ? surface : nil)
            } header: {settingsHeader("Misc")}
        }.listStyle(.insetGrouped)
        .listSectionSpacing(14)
        .environment(\.defaultMinListRowHeight,44)
        .modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground))
        .navigationTitle(model.localized("Settings"))
        .alert("Submit Feedback",isPresented:$showFeedbackOptions) {
            Button("Bug Report") {showBugReport=true}
            Button("Worker Bug Report") {
                if let url=FeedbackReport.workerIssueURL(){openURL(url)}
            }
            Button("Other") {openFeedback(bug:false)}
            Button("Cancel",role:.cancel) {}
        }
    }
    private func settingsDestination(_ page:SettingsPage)->AnyView {
        switch page {
        case .updates: return AnyView(AppUpdatesView(monitor:updates))
        case .garlicSaves: return AnyView(garlicSavesSettings)
        case .localWorker: return AnyView(LocalJBWorkerSettingsView(model:model).modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)))
        case .accounts: return AnyView(accountSettings)
        case .appearance: return AnyView(appearanceSettings)
        case .appIcon: return AnyView(AppIconSettingsView().modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)))
        case .network: return AnyView(networkSettings)
        case .diagnostics: return AnyView(NetworkDiagnosticsView(model:model).modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)))
        case .language: return AnyView(LanguageSettingsView(model:model).modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)))
        case .background: return AnyView(backgroundSettings)
        case .files: return AnyView(filesSettings)
        case .experimental: return AnyView(ExperimentalView(model:model,updates:updates).modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)))
        case .support: return AnyView(supportProjectSettings)
        case .credits: return AnyView(creditsSettings)
        case .legal: return AnyView(legalSettings)
        case .fonts: return AnyView(AppFontSettings().modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)))
        }
    }
    @State private var oracleMessage=""
    @State private var confirmLocalBackendSwitch=false
    private var garlicSavesSettings:some View {
        List {
            Group {
            Section("Hosted server") {
                LabeledContent("Server",value:privacyMode && !model.officialHostedQueue ? model.localized("Hidden in Privacy mode") : (model.officialHostedQueue ? "GarlicSaves" : model.workerOrigin.absoluteString))
                DisclosureGroup("Server settings") {
                    RemoteOracleSettingsView(model:model)
                }
                Label(LocalizedStringKey(model.garlicSavesAuthorizationLabel),systemImage:model.garlicSavesAuthorizationState == .verified ? "checkmark.shield" : (model.garlicSavesAuthorizationState == .checking ? "arrow.triangle.2.circlepath" : "exclamationmark.circle"))
                Button {model.authorize()} label:{
                    Text(model.localized(model.credentials==nil ? "Authorize this installation" : (model.officialHostedQueue ? "Reauthorize GarlicSaves" : "Reauthorize server")))
                }.disabled(model.busy)
                if let code = model.authorization {
                    Text((privacyMode ? model.localized("Hidden in Privacy mode") : "Code \(code.user_code)")).textSelection(.enabled)
                    Link("Open approval page",destination:code.verification_uri)
                }
                if model.authorizationInProgress {
                    if model.status != "Ready" && model.status != "Authorized" {
                        Text(model.displayStatus(model.status,privateMode:privacyMode)).garlicFont(.caption).foregroundStyle(.secondary)
                    }
                } else if let feedback=model.authorizationFeedback {
                    Text(model.displayStatus(feedback,privateMode:privacyMode)).garlicFont(.caption).foregroundStyle(.secondary)
                } else if model.accountStatusRejected {
                    Text(model.localized(GarlicSavesAuthorizationState.reauthorizeMessage)).garlicFont(.caption).foregroundStyle(.secondary)
                }
                if model.authorizationInProgress {Button("Cancel",role:.cancel){model.cancel()}}
                if model.officialHostedQueue {
                    Link("GarlicSaves dashboard",destination:model.workerDashboard)
                } else {
                    Link("Server dashboard",destination:model.workerDashboard)
                }
                NavigationLink {VolunteerWorkerSettingsView(model:model)} label:{
                    settingsRow("Contribute as a Worker",symbol:"heart.circle")
                }
                if model.officialHostedQueue {
                    Button {showGarlicSavesStats=true} label:{
                        settingsRow("GarlicSaves Stats",symbol:"chart.bar.xaxis")
                    }
                }
            }
            Section("Personal Jailbreak Helper - Experimental") {
                NavigationLink(value:SettingsPage.localWorker) {
                    settingsRow("Configure JB PS5",symbol:"gamecontroller",detail:model.localConfig == nil ? model.localized("Not configured") : (privacyMode ? model.localized("Hidden") : model.localConfig?.ip))
                }
                Text("Select your jailbroken PS5 and start the local helper before enabling local processing.").garlicFont(.caption).foregroundStyle(.secondary)
                Toggle("Local save processing",isOn:Binding(get:{model.useLocalWorker},set:{local in
                    if !local && model.interruptedLocalSwitchCount>0 {
                        confirmLocalBackendSwitch=true
                    } else {
                        do{try model.selectBackend(local:local);oracleMessage=""}catch{oracleMessage=error.localizedDescription}
                    }
                })).disabled(!model.canSwitchBackend)
                Text("Decrypt, encrypt and resign using your JB PS5. When off, saves use the selected hosted server.").garlicFont(.caption).foregroundStyle(.secondary)
                if !model.authorizationInProgress,let reason=model.backendSwitchBlockReason {
                    Text(model.localized(reason)).garlicFont(.caption).foregroundStyle(.orange)
                }
                Toggle("Local transfer Oracle",isOn:Binding(get:{model.useLocalTransferOracle},set:{local in
                    do{try model.selectTransferOracle(local:local);oracleMessage=""}catch{oracleMessage=error.localizedDescription}
                })).disabled(!model.canSwitchTransferOracle)
                Text("Use your JB PS5 for pairing and transfer keys. When off, transfers use the selected hosted server.").garlicFont(.caption).foregroundStyle(.secondary)
                if let reason=model.transferOracleSwitchBlockReason,
                   model.authorizationInProgress || model.backendSwitchBlockReason == nil || reason == "Finish the current transfer review before changing the transfer Oracle." {
                    Text(model.localized(reason)).garlicFont(.caption).foregroundStyle(.orange)
                }
                if model.localConfig != nil {
                    Text("Recommended on 5.50 while local transfer key derivation is under investigation: local save processing on, local transfer Oracle off.").garlicFont(.caption).foregroundStyle(.secondary)
                }
                if !oracleMessage.isEmpty {Text(model.localized(privacyMode ? "Hidden in Privacy mode" : oracleMessage)).garlicFont(.caption).foregroundStyle(.secondary)}
            }
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
        }.listStyle(.insetGrouped).modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)).navigationTitle("Oracle")
            .sheet(isPresented:$showGarlicSavesStats) {GarlicSavesStatsDashboard(accent:accent,surface:surface,background:background)}
            .confirmationDialog("Switch to hosted server?",isPresented:$confirmLocalBackendSwitch,titleVisibility:.visible) {
                Button("Switch and requeue interrupted saves") {
                    do{try model.selectBackend(local:false,requeueInterruptedLocal:true);oracleMessage=""}catch{oracleMessage=error.localizedDescription}
                }
                Button("Cancel",role:.cancel) {}
            } message:{
                Text("Interrupted local saves will return to the pending queue. Original files and completed results are kept. Nothing is uploaded until you manually start the queue with the selected server.")
            }

    }
    private var accountSettings:some View {
        List {
            Group {
            if !model.psnAccounts.accounts.isEmpty {
                Section {
                    Picker("Default target account",selection:Binding<UUID?>(get:{model.psnAccounts.defaultID},set:{if let id=$0 {model.setDefaultAccount(id)}})) {
                        ForEach(model.psnAccounts.accounts) {saved in
                            Text(model.privacyAccountName(saved,enabled:privacyMode)).tag(Optional(saved.id))
                        }
                    }.disabled(model.busy)
                } footer:{Text("Used automatically for new target account selections. Existing queued jobs are unchanged.")}
            }
            Section("PSN accounts") {
                if model.psnAccounts.accounts.isEmpty { Text("No saved accounts").foregroundStyle(.secondary) }
                ForEach(model.psnAccounts.accounts) { saved in
                    Button {
                        accountEditor = AccountDraft(id:saved.id,name:saved.name,accountID:saved.accountID)
                    } label: {
                        HStack {
                            VStack(alignment:.leading,spacing:4) {
                                Text(model.privacyAccountName(saved,enabled:privacyMode)).foregroundStyle(.primary)
                                Text((privacyMode ? model.localized("Hidden in Privacy mode") : saved.accountID)).font(.system(.caption,design:.monospaced)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName:"pencil").foregroundStyle(accent)
                        }
                    }.disabled(model.busy)
                    .swipeActions {
                        Button(role:.destructive) { deleteAccount = saved } label: { Label("Delete",systemImage:"trash") }
                            .disabled(model.busy)
                    }
                }
                Button { accountEditor = AccountDraft() } label: { Label("Add account",systemImage:"person.crop.circle.badge.plus") }.disabled(model.busy)
                NavigationLink("Find PSN Account ID") { FindingAccountIDView() }
                Text("Save a display name and the exact 16-character hexadecimal PSN Account ID. These are stored on your device.").garlicFont(.caption).foregroundStyle(.secondary)
                if let error = model.accountsError { Text((privacyMode ? model.localized("Hidden in Privacy mode") : model.localized(error))).garlicFont(.caption).foregroundStyle(.orange) }
            }
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
        }.listStyle(.insetGrouped).modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)).navigationTitle("PSN Accounts")
        .confirmationDialog("Remove saved account?",isPresented:Binding(get:{ deleteAccount != nil },set:{ if !$0 { deleteAccount = nil } }),titleVisibility:.visible) {
            Button("Remove",role:.destructive) {
                if let saved = deleteAccount { model.removeAccount(saved.id) }
                deleteAccount = nil
            }
            Button("Cancel",role:.cancel) { deleteAccount = nil }
        } message: {
            Text("Existing queued jobs keep their original account ID.")
        }
    }
    @State private var pickingSkin=false
    @State private var exportThemeName="My Theme"
    @State private var showExportTheme=false
    @State private var exportedTheme:URL?
    @State private var themeExportError:String?
    private var appearanceSettings:some View {
        List {
            Section("Game artwork") {
                Toggle("Game cover thumbnails",isOn:$downloadGameCovers)
                Text(LocalizedStringKey(DeviceCopy.text("Downloads artwork from PlayStation's image CDN and caches it on this device."))).garlicFont(.caption).foregroundStyle(.secondary)
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
            Section {
                Picker("Appearance",selection:Binding(get:{model.appearanceMode},set:{model.setAppearanceMode($0)})) {
                    ForEach(AppearanceMode.allCases,id:\.self){mode in Text(LocalizedStringKey(mode.rawValue)).tag(mode)}
                }.pickerStyle(.segmented).accessibilityLabel("Color appearance")
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
            Section {
                NavigationLink(value:SettingsPage.appIcon) {
                    settingsRow("App Icon",symbol:"app")
                }
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
            Section {
                NavigationLink(value:SettingsPage.fonts) {
                    settingsRow("Fonts",symbol:"textformat",detail:model.localized(AppFontChoice.name(appFontSelection)))
                }
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
            if UIDevice.current.userInterfaceIdiom == .pad {
                Section {
                    VStack(alignment:.leading,spacing:12) {
                        HStack {
                            Text("Text size").garlicFont(.headline)
                            Spacer()
                            Text(ipadTextScale == 0 ? model.localized("System default") : String(format:"%+d",Int(ipadTextScale)))
                                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Slider(value:$ipadTextScale,in:-2...3,step:1) {
                            Text("Text size")
                        } minimumValueLabel: {
                            Text("A").garlicFont(.caption)
                        } maximumValueLabel: {
                            Text("A").garlicFont(.title2)
                        }
                        .accessibilityValue(Text(ipadTextScale == 0 ? model.localized("System default") : String(format:"%+d",Int(ipadTextScale))))
                        Text("Preview: GarlicTransfer").garlicFont(.body)
                    }
                    Button("Reset text size"){ipadTextScale=0}
                        .disabled(ipadTextScale==0)
                } footer:{
                    Text(LocalizedStringKey(DeviceCopy.text("Adjust the app's text size relative to your system setting.")))
                }
                .listRowBackground(usesCustomSurfaces ? surface : nil)
            }
            Section {
                ScrollView(.horizontal) {
                    HStack(spacing:11) {
                        ForEach(MobileTheme.allCases,id:\.self){theme in
                            appearanceThemeCard(theme)
                        }
                    }.padding(.horizontal,2).padding(.vertical,3)
                }.scrollIndicators(.hidden)
                .listRowInsets(EdgeInsets(top:0,leading:0,bottom:0,trailing:0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } header: {settingsHeader("Theme")}
            Section {
                ColorPicker("Theme accent",selection:Binding(get:{accent},set:{model.setCustomAccent($0)}),supportsOpacity:false)
                ColorPicker("Button color",selection:Binding(get:{buttonColor},set:{model.setPaletteColor("button",$0)}),supportsOpacity:false)
                ColorPicker("Background color",selection:Binding(get:{background},set:{model.setPaletteColor("background",$0)}),supportsOpacity:false)
                ColorPicker("Card color",selection:Binding(get:{surface},set:{model.setPaletteColor("card",$0)}),supportsOpacity:false)
                HStack(spacing:12) {
                    Label("Theme accent",systemImage:"sparkles").garlicFont(.caption,weight:.medium).foregroundStyle(accent)
                    Spacer(minLength:4)
                    Text("Button color").garlicFont(.caption,weight:.semibold).padding(.horizontal,12).padding(.vertical,8)
                        .foregroundStyle(buttonLabelColor)
                        .background(buttonColor,in:RoundedRectangle(cornerRadius:8))
                }.padding(10).background(surface,in:RoundedRectangle(cornerRadius:10))
                    .padding(6).background(background,in:RoundedRectangle(cornerRadius:12))
                if model.customAccentHex != nil || !model.customPalette.isEmpty {
                    Button("Reset theme colors"){model.resetCustomPalette();exportedTheme=nil}
                }
                Button {showExportTheme=true} label:{Label("Export Theme as Skin",systemImage:"square.and.arrow.up")}
                if let exportedTheme {ShareLink(item:exportedTheme){Label("Share exported skin",systemImage:"square.and.arrow.up")}}
            } header:{settingsHeader("Custom colors")} footer:{
                Text("Theme accent controls icons, links and selection highlights. Button color controls styled action buttons. Card color controls app panels and list rows. Export saves the current palette as a skin ZIP.")
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
            Section {
                Button {
                    model.reportSkinEvent("Choose a skin ZIP or JSON.")
                    pickingSkin=true
                } label:{
                    Label("Import Skin",systemImage:"square.and.arrow.down")
                }.disabled(model.importingSkin || pickingSkin)
                Button {model.importSkinFolder()} label:{
                    Label("Import from Skins folder",systemImage:"folder")
                }.disabled(model.importingSkin || pickingSkin)
                if model.importingSkin {ProgressView()}
                ForEach(model.localSkins.skins){skin in
                    Button {model.selectSkin(skin.id)} label:{
                        HStack(spacing:12) {
                            Circle().fill(skin.accent).frame(width:24,height:24)
                            VStack(alignment:.leading,spacing:3) {
                                Text(skin.definition.name).foregroundStyle(.primary)
                                Text(skin.definition.usesNativeEBTLayout ? model.localized("Light & Dark · Native layout") : model.localized(skin.definition.mode.capitalized)+(skin.definition.desktopLayout ? " · "+model.localized("Native colors") : "")).garlicFont(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.activeSkin?.id==skin.id {Image(systemName:"checkmark").foregroundStyle(accent)}
                        }
                    }.swipeActions {
                        Button(role:.destructive){model.removeSkin(skin.id)} label:{Label("Delete",systemImage:"trash")}
                    }
                    .accessibilityAddTraits(model.activeSkin?.id==skin.id ? .isSelected : [])
                }
                if !model.skinStatus.isEmpty {Text(model.localized(privacyMode ? "Hidden in Privacy mode" : model.skinStatus)).garlicFont(.caption).foregroundStyle(.secondary)}
            } header:{settingsHeader("Skins")}
            .listRowBackground(usesCustomSurfaces ? surface : nil)
        }.listStyle(.insetGrouped)
        .listSectionSpacing(18)
        .modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground))
        .navigationTitle("Appearance")
        .onAppear {model.prepareSkinFolder()}
        .alert("Export Theme as Skin",isPresented:$showExportTheme) {
            TextField("Skin name",text:$exportThemeName)
            Button("Export") {
                do {
                    exportedTheme=try model.exportPalette(name:exportThemeName,scheme:colorScheme,background:background,card:surface,accent:accent,button:buttonColor)
                } catch {themeExportError=error.localizedDescription}
            }
            Button("Cancel",role:.cancel){}
        }
        .alert("Export failed",isPresented:Binding(get:{themeExportError != nil},set:{if !$0 {themeExportError=nil}})) {
            Button("OK",role:.cancel){themeExportError=nil}
        } message:{Text(model.localized(themeExportError ?? ""))}
        .sheet(isPresented:$pickingSkin) {
            SkinDocumentPicker(onPick:{url in
                model.importSkinFile(url)
                pickingSkin=false
            },onCancel:{
                model.reportSkinEvent("Skin selection cancelled.")
                pickingSkin=false
            })
        }
    }
    private func appearanceThemeCard(_ theme:MobileTheme)->some View {
        let selected=model.activeSkin==nil && model.theme==theme
        return Button {
            model.setTheme(theme)
        } label:{
            VStack(spacing:8) {
                Circle().fill(theme.accent)
                    .frame(width:32,height:32)
                    .overlay {Circle().strokeBorder(Color.primary.opacity(0.16),lineWidth:2)}
                    .accessibilityHidden(true)
                Text(LocalizedStringKey(theme.rawValue)).garlicFont(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal:false,vertical:true)
            }.padding(.horizontal,8).padding(.vertical,12)
                .frame(minHeight:90).frame(width:106)
                .background(Color(uiColor:.secondarySystemGroupedBackground),in:RoundedRectangle(cornerRadius:20))
                .overlay {RoundedRectangle(cornerRadius:20).strokeBorder(selected ? accent : Color.clear,lineWidth:2)}
        }.buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private var networkSettings:some View {
        List {
            Group {
            Section("Local network") {
                Toggle("Automatically reconnect PS5",isOn:Binding(get:{model.autoReconnect},set:{model.setAutoReconnect($0)}))
                Text("Restore your saved console when the app opens or returns to the foreground. Retry while the app is active if the console is offline. No transfer is started automatically.").garlicFont(.caption).foregroundStyle(.secondary)
                Button("Open app settings") {
                    if let url = URL(string:UIApplication.openSettingsURLString) { openURL(url) }
                }
                Text("Allow Local Network access. Automatic discovery checks the saved address first, then up to 1,022 addresses on the current private Wi-Fi subnet. Enter the IP manually if your console is outside that search range.").garlicFont(.caption).foregroundStyle(.secondary)
            }
            Section("Network Proxy") {
                OnlineProxyView(model:model)
            }
            Section("Diagnostics") {
                NavigationLink(value:SettingsPage.diagnostics) {Label("Network Diagnostics",systemImage:"network")}
                    .disabled(model.busy)
                Text("Run socket and port diagnostics only when you are not transferring files.").garlicFont(.caption).foregroundStyle(.secondary)
            }
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
        }.listStyle(.insetGrouped).modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)).navigationTitle("Networking")

    }
    private var backgroundSettings:some View {
        List {
            Group {
            Section("Background work") {
                Toggle("Keep screen awake during work",isOn:Binding(get:{model.keepAwake},set:{model.setKeepAwake($0)}))
                Toggle("Continue work in background",isOn:Binding(get:{model.backgroundWork},set:{model.setBackgroundWork($0)})).disabled(model.busy)
                Text("The system grants background time at its discretion. Keep the app open for long PS5 transfers. Interrupted worker jobs resume only when you tap Start / resume queue. Interrupted PS5 transfers may need a new session. Active save data remains accessible after the first unlock until reboot. Credentials remain protected by Keychain.").garlicFont(.caption).foregroundStyle(.secondary)
            }
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
        }.listStyle(.insetGrouped).modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)).navigationTitle("Background Work")

    }
    @State private var filesUpdateAlert=false
    @State private var requestedFilesUpdate=false
    private var filesSettings:some View {
        List {
            Group {
            Section("Files") {
                Button {
                    requestedFilesUpdate=true
                    model.publishExistingFiles()
                } label: {
                    Label(LocalizedStringKey(model.publishingFiles ? "Updating…" : "Update Files"),systemImage:"arrow.clockwise")
                }.disabled(model.publishingFiles)
            }
            Section("Save management") {
                NavigationLink {DeleteSavesView(model:model)} label:{Label("Delete Saves",systemImage:"trash")}
            }
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
        }.listStyle(.insetGrouped).modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)).navigationTitle("Files & Storage")
        .onChange(of:model.publishingFiles){_,publishing in
            if !publishing && requestedFilesUpdate {
                requestedFilesUpdate=false;filesUpdateAlert=true
            }
        }
        .alert("Update Files",isPresented:$filesUpdateAlert) {
            Button("OK",role:.cancel){}
        } message:{Text(model.localized(privacyMode ? "Hidden in Privacy mode" : model.filesStatus))}

    }
    private var legalSettings:some View {
        List {
            Section("Privacy & terms") {
                Text("GarlicTransfer iOS is an unofficial open-source client. Keep backups and use only consoles and saves you are authorized to access.")
                NavigationLink {
                    LegalDocumentView(document:"PRIVACY",title:"Privacy Policy")
                } label:{Label("Privacy Policy",systemImage:"hand.raised")}
                NavigationLink {
                    LegalDocumentView(document:"TERMS",title:"Terms of Use")
                } label:{Label("Terms of Use",systemImage:"doc.text")}
            }
            Section("Data management") {
                Text("Local deletion does not delete data held by GarlicSaves, GitHub or other services. Review exported copies in Files and revoke unused credentials with the provider.")
                NavigationLink(value:SettingsPage.files){Label("Files & Storage",systemImage:"folder")}
                NavigationLink(value:SettingsPage.accounts){Label("PSN Accounts",systemImage:"person.crop.circle")}
                NavigationLink(value:SettingsPage.garlicSaves){Label("Oracle / GarlicSaves",systemImage:"checkmark.shield")}
                NavigationLink(value:SettingsPage.updates){Label("Check for Updates",systemImage:"arrow.triangle.2.circlepath")}
                NavigationLink(value:SettingsPage.diagnostics){Label("Diagnostics",systemImage:"stethoscope")}
            }
            Section("Third-party services") {
                Text("Support is optional. Payments, renewals, refunds and server data requests are handled by the relevant external provider. Review its terms and final price before paying.")
                Link("GarlicSaves dashboard",destination:model.workerDashboard)
            }
            Section("Licenses") {
                NavigationLink {
                    LegalDocumentView(document:"LICENSE",title:"GPL-3.0 license")
                } label:{Label("GPL-3.0 license",systemImage:"doc.plaintext")}
                NavigationLink {
                    LegalDocumentView(document:"THIRD_PARTY_NOTICES",title:"Third-party notices")
                } label:{Label("Third-party notices",systemImage:"doc.on.doc")}
                NavigationLink(value:SettingsPage.credits){Label("Credits",systemImage:"person.2")}
            }
            Section("Developer contact") {
                Text("Contact the iOS maintainer through GitHub. Do not include saves, account IDs, credentials or other private data in public reports.")
                Link("GarlicTransfer iOS GitHub",destination:URL(string:"https://github.com/jxz4y/GarlicTransfer-iOS")!)
                NavigationLink {
                    LegalDocumentView(document:"SECURITY",title:"Security policy")
                } label:{Label("Security policy",systemImage:"lock.shield")}
            }
        }.listStyle(.insetGrouped).navigationTitle("Legal & Privacy")
        // Use system colors and fonts here even if a custom skin has low contrast.
    }
    private var creditsSettings:some View {
        List {
            Group {
                Section("Credits") {
                    Link("GarlicSaves",destination:URL(string:"https://garlicsaves.com")!)
                    Link(destination:URL(string:"https://github.com/earthonion/GarlicTransfer")!) {
                        VStack(alignment:.leading,spacing:4) {
                            Text("GarlicTransfer · earthonion")
                            Text("Original project and contributors").garlicFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Link(destination:URL(string:"https://github.com/jxz4y/GarlicTransfer-iOS")!) {
                        VStack(alignment:.leading,spacing:4) {
                            Text("GarlicTransfer iOS · jxz4y")
                            Text("Standalone iOS development").garlicFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Link(destination:URL(string:"https://github.com/Rival99900/GarlicTransferEnhanced")!) {
                        VStack(alignment:.leading,spacing:4) {
                            Text("GarlicTransfer Enhanced · Rival99900")
                            Text("Release distribution inspiration").garlicFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Link("ReRegion · m2k7m",destination:URL(string:"https://github.com/m2k7m/re-region-web")!)
                    VStack(alignment:.leading,spacing:4) {
                        Text(verbatim:"nobunaga_ita")
                        Text("Local Jailbreak & Compatibility Testing").garlicFont(.caption).foregroundStyle(.secondary)
                        Text("Firmware 5.50").garlicFont(.caption2).foregroundStyle(.secondary)
                    }
                    VStack(alignment:.leading,spacing:4) {
                        Text(verbatim:"isaacm080")
                        Text("GarlicSaves Worker & Compatibility Testing").garlicFont(.caption).foregroundStyle(.secondary)
                        Text("Firmware 13.60").garlicFont(.caption2).foregroundStyle(.secondary)
                    }
                }
                Section("Artwork & Attribution") {
                    Text("All game covers, artwork, logos and trademarks belong to their respective owners. GarlicTransfer iOS displays game artwork for identification purposes and does not claim ownership of these assets.")
                        .garlicFont(.footnote).foregroundStyle(.secondary)
                    Text("Original GarlicTransfer icon · earthonion and contributors").garlicFont(.footnote)
                    Link("PlayStation-Titles · andshrew",destination:URL(string:"https://github.com/andshrew/PlayStation-Titles")!)
                    Link("SharpEmu · Game cover catalogue",destination:URL(string:"https://github.com/sharpemu/sharpemu-site")!)
                    NavigationLink {
                        LegalDocumentView(document:"OFL-Rajdhani",title:"Rajdhani · SIL Open Font License")
                    } label:{Text("Rajdhani · SIL Open Font License")}
                    Text("Sony, PlayStation and PS5 are trademarks of their respective owners. This is an unofficial project.").garlicFont(.footnote).foregroundStyle(.secondary)
                }
                Section("Licenses") {
                    Link("Third-party notices",destination:URL(string:"https://github.com/jxz4y/GarlicTransfer-iOS/blob/main/THIRD_PARTY_NOTICES.md")!)
                    Link("GPL-3.0 license",destination:URL(string:"https://github.com/jxz4y/GarlicTransfer-iOS/blob/main/LICENSE")!)
                }
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
        }.listStyle(.insetGrouped)
         .modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground))
         .navigationTitle("Credits")
    }
    private var supportProjectSettings:some View {
        List {
            Group {
                Section {
                    Link(destination:URL(string:"https://garlicsaves.com/donate/priority")!) {
                        settingsRow("GarlicSaves priority queue",symbol:"bolt.fill",external:true)
                    }
                    Link(destination:URL(string:"https://github.com/earthonion/GarlicTransfer")!) {
                        settingsRow("Original GarlicTransfer project",symbol:"chevron.left.forwardslash.chevron.right",external:true)
                    }
                    Link(destination:URL(string:"https://ko-fi.com/earthonion")!) {
                        settingsRow("earthonion on Ko-fi",symbol:"heart.fill",external:true)
                    }
                } header:{settingsHeader("Original project")}
                Section {
                    Link(destination:URL(string:"https://github.com/jxz4y/GarlicTransfer-iOS")!) {
                        settingsRow("GarlicTransfer iOS GitHub",symbol:UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone",external:true)
                    }
                    Link(destination:URL(string:"https://ko-fi.com/jxzvy")!) {
                        settingsRow("Jxzvy on Ko-fi",symbol:"heart",external:true)
                    }
                    Link(destination:URL(string:"https://github.com/Rival99900/GarlicTransferEnhanced")!) {
                        settingsRow("GarlicTransfer Enhanced",symbol:"arrow.up.right",external:true)
                    }
                    Link(destination:URL(string:"https://ko-fi.com/rival960")!) {
                        settingsRow("Rival960 on Ko-fi",symbol:"heart",external:true)
                    }
                    NavigationLink(value:SettingsPage.credits) {
                        settingsRow("Credits",symbol:"person.2")
                    }
                } footer:{
                    VStack(spacing:4) {
                        Text("Support is always optional.")
                        Text("Priority access is managed by GarlicSaves.")
                    }.multilineTextAlignment(.center)
                        .frame(maxWidth:.infinity)
                        .padding(.vertical,6)
                        .textCase(nil)
                }
            }.listRowBackground(usesCustomSurfaces ? surface : nil)
        }.listStyle(.insetGrouped).modifier(EBTListStyle(enabled:usesEBT && model.paletteColor("background")==nil,skinBackground:skinListBackground)).navigationTitle("Support the project")
    }

}

private struct AccountDraft: Identifiable {
    var id: UUID?
    var name = ""
    var accountID = ""
}
@MainActor private struct AccountEditorView: View {
    @Environment(\.garlicScreenPalette) private var palette
    @AppStorage("privacyMode") private var privacyMode=false
    let draft: AccountDraft
    @ObservedObject var model: Model
    var allowDownloadSession = false
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var accountID = ""
    @State private var error: String?
    var body: some View {
        NavigationStack {
            Form {
                Group {
                Section("Account details") {
                    PrivacyTextField("Name or PSN username",text:$name)
                    PrivacyTextField("16-character Account ID",text:limitedAccountIDBinding($accountID)).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if let reverse = AccountID.reversed(accountID.trimmingCharacters(in:.whitespacesAndNewlines)) {
                        Text((privacyMode ? model.localized("Hidden in Privacy mode") : model.localized("Byte-reversed")+" · "+reverse)).garlicFont(.caption).textSelection(.enabled)
                    }
                }
                if let error { Text(privacyMode ? model.localized("Hidden in Privacy mode") : model.localized(error)).foregroundStyle(.orange) }
                if !model.canSaveAccount(id:draft.id,allowDownloadSession:allowDownloadSession),let message=model.accountsError {
                    Text(model.localized(message)).foregroundStyle(.orange)
                }
                NavigationLink("Find Account ID") { FindingAccountIDView() }
                Text("The name is a local label. The exact hexadecimal ID is used for save operations, it is not automatically reversed.").garlicFont(.caption).foregroundStyle(.secondary)
                }.listRowBackground(palette.card)
            }.garlicListBackground(palette.background)
            .navigationTitle(LocalizedStringKey(draft.id == nil ? "Add account" : "Edit account"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("Save") {
                        do {
                            try model.saveAccount(id:draft.id,name:name,accountID:accountID,allowDownloadSession:allowDownloadSession)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }.disabled(!model.canSaveAccount(id:draft.id,allowDownloadSession:allowDownloadSession))
                }
            }
            .onAppear { name = draft.name; accountID = draft.accountID }
        }
    }
}

private struct FindingAccountIDView: View {
    @Environment(\.garlicScreenPalette) private var palette
    var body: some View {
        List {
            Group {
            Section("Find your ID on PS5") {
                Text("1. Connect to your paired PS5, then tap Download Saves.")
                Text("2. Connect and browse saves. Under PSN Profiles, find your profile and copy its Account ID.")
                Text("3. Tap Add to profile to save it to PSN Accounts, or copy the ID into the Encrypt or Resign account field.")
                Text("If the catalogue has no Account ID, download a save belonging to that profile and decrypt it. The completed result shows its Account ID when available.")
            }
            Section("Find your ID on PS4") {
                Text("Copy a save to USB using the PS4's saved data settings. On a computer, open USB:/PS4/SAVEDATA/. The 16-character hexadecimal folder name is the account ID.")
            }
            Section("Account ID example") {
                Text("0123456789abcdef").font(.system(.body,design:.monospaced)).textSelection(.enabled)
                Text("An Account ID is not your PSN username. Keep the exact value from the save. Missing or inconsistent metadata may prevent detection.").garlicFont(.caption)
            }
            }.listRowBackground(palette.card)
        }.garlicListBackground(palette.background).navigationTitle("Finding your Account ID").navigationBarTitleDisplayMode(.inline)
    }
}


private struct HandoffDraft: Identifiable {
    let id = UUID()
    let operation: GarlicCore.Operation
    var initial: UUID?
    var scopedIDs: Set<UUID>? = nil
}
@MainActor private struct HandoffView: View {
    @AppStorage("privacyMode") private var privacyMode=false
    let draft:HandoffDraft
    @ObservedObject var model:Model
    let accent:Color
    let buttonColor:Color
    let surface:Color
    let background:Color
    let showCovers:Bool
    let submit:([UUID],String)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected:Set<UUID> = []
    @State private var accountID:UUID?
    @State private var manual=""
    @State private var expandedGroups:Set<String> = []
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private struct Choice:Identifiable {
        let id:UUID
        let filename:String
        let kind:String
        let title:String
        let titleKey:String
        let ownerKey:String
        let ownerName:String
        let account:String?
        let batch:String
        let date:Date?
    }
    private struct ChoiceGroup:Identifiable {
        let id:String
        let entries:[Choice]
        var date:Date? {entries.compactMap(\.date).min()}
    }
    private func fileDate(_ url:URL?)->Date? {
        guard let url else{return nil}
        return try? url.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
    }
    private var candidates:[Choice] {
        let originals=Dictionary(model.downloadedFiles.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        let items=Dictionary(model.items.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        func included(_ id:UUID)->Bool {draft.scopedIDs?.contains(id) ?? true}
        func original(_ item:Item)->DownloadedFile? {
            var next=item.sourceResultID,visited=Set<UUID>()
            while let id=next,visited.insert(id).inserted {
                if let original=originals[id] {return original}
                next=items[id]?.sourceResultID
            }
            return nil
        }
        func savedName(_ account:String?)->String? {
            guard let account else{return nil}
            return model.psnAccounts.accounts.first(where:{$0.accountID.lowercased()==account.lowercased()})?.name
        }
        func selection(_ file:DownloadedFile)->String {
            file.downloadSelectionID?.uuidString ?? model.downloadedURL(file).deletingLastPathComponent().lastPathComponent
        }
        var choices=model.items.filter{item in
            item.phase=="done" && included(item.id) && (draft.operation == .encrypt ? item.operation == .decrypt : (item.operation == .encrypt || item.operation == .resign)) && (draft.operation != .decrypt || model.resultURL(item) != nil)
        }.map{item -> Choice in
            let source=original(item)
            let account=item.operation == .decrypt ? item.ownerID : (item.account.isEmpty ? nil : item.account)
            let validAccount=account.flatMap{AccountID.valid($0) && $0 != "0000000000000000" ? $0.lowercased() : nil}
            let ownerKey:String
            let ownerName:String
            if item.operation == .decrypt,let source {
                ownerKey="console:"+source.owner.lowercased();ownerName=source.displayOwner
            } else if let validAccount {
                ownerKey="account:"+validAccount;ownerName=savedName(validAccount) ?? validAccount
            } else {
                ownerKey="unknown:"+item.id.uuidString;ownerName=model.localized("Unknown user")
            }
            let titleID=SaveGameGrouping.resolve(item.id,target:{items[$0]?.targetTitleID},parent:{items[$0]?.sourceResultID},original:{originals[$0]?.title})
            let title=titleID.map{GameTitles.name($0)} ?? model.localized("Imported saves")
            let batch=(item.batchID?.uuidString ?? item.id.uuidString)+":"+(source.map{selection($0)} ?? "imported")
            let kind=item.directUploadImport == true ? "Imported encrypted save" : (item.operation == .decrypt ? "Decrypted save" : (item.operation == .encrypt ? "Encrypted result" : "Resigned result"))
            return Choice(id:item.id,filename:item.filename,kind:kind,title:title,titleKey:titleID ?? "imported",ownerKey:ownerKey,ownerName:ownerName,account:validAccount,batch:batch,date:item.completedAt ?? fileDate(model.resultURL(item)))
        }
        if draft.operation == .resign {
            choices += model.downloadedFiles.filter{included($0.id) && $0.size>4096 && $0.size<=UInt64(model.saveInputLimit) && BatchDecryptPolicy.safeName($0.name)}.map{file in
                Choice(id:file.id,filename:file.name,kind:"Encrypted original",title:file.gameName,titleKey:file.title,ownerKey:"console:"+file.owner.lowercased(),ownerName:file.displayOwner,account:nil,batch:selection(file),date:file.downloadedAt ?? fileDate(model.downloadedURL(file)))
            }
        }
        return choices
    }
    private func groups(_ choices:[Choice])->[ChoiceGroup] {
        Dictionary(grouping:choices){$0.kind+"|"+$0.titleKey+"|"+$0.ownerKey+"|"+$0.batch}.map{id,entries in
            ChoiceGroup(id:id,entries:entries.sorted{$0.filename.localizedStandardCompare($1.filename) == .orderedAscending})
        }.sorted{lhs,rhs in
            let a=lhs.entries.first!,b=rhs.entries.first!
            if a.title != b.title {return a.title.localizedStandardCompare(b.title) == .orderedAscending}
            if a.ownerKey != b.ownerKey {return a.ownerKey<b.ownerKey}
            let ad=lhs.date ?? .distantPast,bd=rhs.date ?? .distantPast
            return ad==bd ? lhs.id<rhs.id : ad>bd
        }
    }
    private func panel<Content:View>(selected:Bool=false,@ViewBuilder content:()->Content)->some View {
        content()
            .padding(14)
            .frame(maxWidth:.infinity,alignment:.leading)
            .background(surface,in:RoundedRectangle(cornerRadius:18))
            .overlay {
                RoundedRectangle(cornerRadius:18)
                    .strokeBorder(selected ? accent.opacity(0.8) : Color.primary.opacity(0.12),lineWidth:selected ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
    }
    private func heading(_ title:LocalizedStringKey,subtitle:LocalizedStringKey,symbol:String)->some View {
        HStack(alignment:.top,spacing:10) {
            Image(systemName:symbol).garlicFont(.title3,weight:.medium).foregroundStyle(accent)
                .frame(width:26).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:3) {
                Text(title).garlicFont(.headline)
                Text(subtitle).garlicFont(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
    private func selectionSymbol(_ count:Int,total:Int)->String {
        count==0 ? "square" : (count==total ? "checkmark.square.fill" : "minus.square.fill")
    }
    private func toggleBatch(_ ids:Set<UUID>) {
        if ids.isSubset(of:selected) {selected.subtract(ids)} else {selected.formUnion(ids)}
    }
    private func accountCard()->some View {
        panel {
            VStack(alignment:.leading,spacing:12) {
                Menu {
                    Button {accountID=nil} label:{
                        if accountID==nil {Label("Enter manually",systemImage:"checkmark")}
                        else {Text("Enter manually")}
                    }
                    ForEach(model.psnAccounts.accounts){account in
                        Button {accountID=account.id} label:{
                            if accountID==account.id {Label(model.privacyAccountName(account,enabled:privacyMode),systemImage:"checkmark")}
                            else {Text(model.privacyAccountName(account,enabled:privacyMode))}
                        }
                    }
                } label:{
                    HStack(spacing:12) {
                        Image(systemName:"person.fill").garlicFont(.title3)
                            .foregroundStyle(accent)
                            .frame(width:44,height:44)
                            .background(accent.opacity(0.15),in:RoundedRectangle(cornerRadius:12))
                        VStack(alignment:.leading,spacing:4) {
                            if let saved=model.psnAccounts.accounts.first(where:{$0.id==accountID}) {
                                Text(model.privacyAccountName(saved,enabled:privacyMode)).garlicFont(.headline).foregroundStyle(.primary)
                                Text(privacyMode ? model.localized("Hidden in Privacy mode") : saved.accountID)
                                    .font(.system(.caption,design:.monospaced)).foregroundStyle(.secondary)
                            } else {
                                Text("Enter manually").garlicFont(.headline).foregroundStyle(.primary)
                            }
                        }
                        Spacer(minLength:8)
                        Image(systemName:"chevron.up.chevron.down").garlicFont(.caption,weight:.semibold).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.accessibilityLabel(Text("Target account"))
                    .accessibilityValue(Text(model.psnAccounts.accounts.first(where:{$0.id==accountID}).map{model.privacyAccountName($0,enabled:privacyMode)} ?? model.localized("Enter manually")))
                if accountID==nil {
                    Divider()
                    PrivacyTextField("16-character Account ID",text:limitedAccountIDBinding($manual))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            }
        }
    }
    @ViewBuilder private func choiceCard(_ group:ChoiceGroup,ownerNumbers:[String:Int])->some View {
        if let first=group.entries.first {
            let ids=Set(group.entries.map(\.id))
            let count=ids.intersection(selected).count
            let expanded=expandedGroups.contains(group.id)
            panel(selected:count>0) {
                VStack(alignment:.leading,spacing:12) {
                    HStack(alignment:.top,spacing:13) {
                        GameCoverThumbnail(titleID:first.titleKey,accent:accent,enabled:showCovers,width:60,height:84)
                        VStack(alignment:.leading,spacing:6) {
                            Text(first.title).garlicFont(.headline).fixedSize(horizontal:false,vertical:true)
                            Text(LocalizedStringKey(first.kind))
                                .garlicFont(.caption,weight:.medium).foregroundStyle(accent)
                                .padding(.horizontal,8).padding(.vertical,4)
                                .background(accent.opacity(0.12),in:Capsule())
                            ViewThatFits(in:.horizontal) {
                                HStack(spacing:12) {
                                    ownerLabel(first,ownerNumbers:ownerNumbers)
                                    dateLabel(group)
                                }.fixedSize(horizontal:true,vertical:false)
                                VStack(alignment:.leading,spacing:5) {
                                    ownerLabel(first,ownerNumbers:ownerNumbers)
                                    dateLabel(group)
                                }
                            }.garlicFont(.caption).foregroundStyle(.secondary)
                            Label {
                                Text("\(ids.count) saves")
                            } icon:{Image(systemName:"square.stack.3d.up")}
                                .garlicFont(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }
                    Divider()
                    let controlsLayout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment:.leading,spacing:8)) : AnyLayout(HStackLayout(spacing:8))
                    controlsLayout {
                        Button {toggleBatch(ids)} label:{
                            Label {
                                Text(LocalizedStringKey(count==ids.count ? "Deselect batch" : "Select batch"))
                                    .garlicFont(.subheadline,weight:.medium)
                            } icon:{
                                Image(systemName:selectionSymbol(count,total:ids.count)).garlicFont(.title3)
                            }
                            .foregroundStyle(accent)
                            .frame(minHeight:44)
                        }.buttonStyle(.plain)
                            .accessibilityAddTraits(count==ids.count ? .isSelected : [])
                        if !dynamicTypeSize.isAccessibilitySize {Spacer(minLength:4)}
                        Button {
                            if expanded {expandedGroups.remove(group.id)} else {expandedGroups.insert(group.id)}
                        } label:{
                            HStack(spacing:7) {
                                Text("\(count) of \(ids.count) selected").garlicFont(.caption).foregroundStyle(.secondary)
                                Image(systemName:expanded ? "chevron.down" : "chevron.right")
                                    .garlicFont(.caption,weight:.semibold).foregroundStyle(accent)
                            }.frame(minHeight:44).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .accessibilityLabel(Text(LocalizedStringKey(expanded ? "Collapse batch" : "Expand batch")))
                            .accessibilityValue(Text("\(count) of \(ids.count) selected"))
                    }
                    if expanded {
                        Divider()
                        ForEach(group.entries){entry in
                            Button {
                                if selected.contains(entry.id) {selected.remove(entry.id)} else {selected.insert(entry.id)}
                            } label:{
                                HStack(alignment:.top,spacing:10) {
                                    Image(systemName:selected.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                        .garlicFont(.title3).foregroundStyle(selected.contains(entry.id) ? accent : Color.secondary)
                                    VStack(alignment:.leading,spacing:4) {
                                        Text(entry.filename).garlicFont(.subheadline).foregroundStyle(.primary)
                                        if !privacyMode,let account=entry.account {Text(account).garlicFont(.caption).foregroundStyle(.secondary)}
                                    }
                                    Spacer(minLength:0)
                                }.frame(minHeight:44,alignment:.leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .accessibilityAddTraits(selected.contains(entry.id) ? .isSelected : [])
                            if entry.id != group.entries.last?.id {Divider()}
                        }
                    }
                }
            }
        }
    }
    @ViewBuilder private func ownerLabel(_ entry:Choice,ownerNumbers:[String:Int])->some View {
        Label {
            if privacyMode {Text("User \(ownerNumbers[entry.ownerKey] ?? 1)")}
            else {Text(entry.ownerName)}
        } icon:{Image(systemName:"person")}
    }
    @ViewBuilder private func dateLabel(_ group:ChoiceGroup)->some View {
        Label {
            if let date=group.date {Text(date.formatted(date:.abbreviated,time:.shortened))}
            else {Text("Date unavailable")}
        } icon:{Image(systemName:"calendar")}
    }
    private var target:String {
        if draft.operation == .decrypt {return ""}
        return model.psnAccounts.accounts.first{$0.id==accountID}?.accountID ?? manual.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
    }
    var body:some View {
        let choices=candidates
        let ids=Set(choices.map(\.id))
        let selectedCount=ids.intersection(selected).count
        let ownerNumbers=Dictionary(uniqueKeysWithValues:Set(choices.map(\.ownerKey)).sorted().enumerated().map{($0.element,$0.offset+1)})
        NavigationStack {
            ScrollView {
                LazyVStack(alignment:.leading,spacing:18) {
                    if draft.operation != .decrypt {
                        heading("Target account",subtitle:"Choose the destination account",symbol:"person.crop.circle")
                        accountCard()
                    }
                    heading("Choose results",subtitle:draft.operation == .decrypt ? "Select completed encrypted results to decrypt." : (draft.operation == .encrypt ? "Select decrypted saves to encrypt for the target account." : "Select encrypted originals or completed encrypted results to resign."),symbol:"square.stack.3d.up")
                    HStack {
                        Text("\(selectedCount) of \(ids.count) selected").garlicFont(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                        Button(LocalizedStringKey(!ids.isEmpty && ids.isSubset(of:selected) ? "Deselect all" : "Select all")) {
                            selected=ids.isSubset(of:selected) ? [] : ids
                        }.garlicFont(.subheadline,weight:.medium).disabled(ids.isEmpty)
                    }
                    if choices.isEmpty {
                        panel {Label("No compatible saves available",systemImage:"tray").foregroundStyle(.secondary)}
                    }
                    ForEach(groups(choices)){group in
                        choiceCard(group,ownerNumbers:ownerNumbers)
                    }
                    panel {
                        HStack(alignment:.top,spacing:10) {
                            Image(systemName:"info.circle").garlicFont(.title3).foregroundStyle(accent).accessibilityHidden(true)
                            Text(LocalizedStringKey(draft.operation == .decrypt ? "Decryption creates separate results. Existing files stay unchanged." : (draft.operation == .encrypt ? "Each selected save is rebuilt from its current folder in Files. Keep it in its original location. Existing private backups stay unchanged." : "Encrypted saves are resigned without rebuilding them. Batch resigning may combine compatible saves. Existing files stay unchanged.")))
                                .garlicFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                        }
                    }
                }.frame(maxWidth:680).padding(18).frame(maxWidth:.infinity)
            }
            .background(background.ignoresSafeArea())
            .navigationTitle(LocalizedStringKey(draft.operation == .decrypt ? "Decrypt encrypted saves" : (draft.operation == .encrypt ? "Encrypt saves" : "Resign encrypted saves")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {Button("Cancel"){dismiss()}}
                ToolbarItem(placement:.confirmationAction) {
                    Button("Queue \(selectedCount)") {
                        submit(choices.filter{selected.contains($0.id)}.map(\.id),target)
                        dismiss()
                    }.buttonStyle(.borderedProminent).tint(buttonColor).controlSize(.small).fontWeight(.semibold)
                        .disabled(selectedCount==0 || (draft.operation != .decrypt && !AccountID.valid(target)) || !model.canManageSaves)
                }
            }
            .tint(accent)
            .onAppear {
                selected=draft.initial.map{Set([$0])} ?? (draft.scopedIDs == nil ? [] : ids)
                selected.formIntersection(ids)
                accountID=model.psnAccounts.defaultID
            }
        }
    }
}

@MainActor struct DownloadView: View {
    @ObservedObject private var updates=UpdateMonitor.shared
    @Environment(\.garlicScreenPalette) private var palette
    @AppStorage("privacyMode") private var privacyMode=false
    // The compact download layout is now standard for every installation.
    private let experimentalLayout=true
    @ObservedObject var model: Model
    let onSaves: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<UInt32> = []
    @State private var confirmReboot = false
    @State private var confirmCancel = false
    @State private var ownerFilter = ""
    @State private var search = ""
    @State private var accountEditor: AccountDraft?
    @State private var profilesExpanded=false
    private var canFinishSession:Bool {model.downloading && (model.downloadPhase == "select" || model.downloadPhase == "finish")}

    private var owners: [String] {
        Array(Set(model.downloadEntries.map(\.owner))).sorted()
    }
    private var entryIDs: [UInt32] { model.downloadEntries.map(\.id) }
    private func ownerName(_ id: String) -> String {
        model.downloadEntries.first(where: { $0.owner == id })?.ownerName ?? id
    }
    private var visible: [ConsoleSaveEntry] {
        let filtered = model.downloadEntries.filter { entry in
            (ownerFilter.isEmpty || entry.owner == ownerFilter) &&
            GameTitles.index.matches(query: search, values: [entry.title, entry.titleID, entry.ownerName, entry.owner])
        }
        return filtered.sorted {
            if $0.title != $1.title {
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
            return $0.id < $1.id
        }
    }
    private var selectedBytes:UInt64 {
        model.downloadEntries.filter{selection.contains($0.id)}.reduce(0){sum,entry in
            sum+UInt64(max(0,min(entry.size,512*1024*1024)))
        }
    }
    private var visibleOwners: [String] {
        Array(Set(visible.map(\.owner))).sorted()
    }
    private func entries(for owner: String) -> [ConsoleSaveEntry] {
        visible.filter { $0.owner == owner }
    }
    private func selectionBinding(_ id: UInt32) -> Binding<Bool> {
        Binding(get: { selection.contains(id) }, set: { value in
            if value { selection.insert(id) } else { selection.remove(id) }
        })
    }
    private func start() {
        selection = []
        ownerFilter = ""
        search = ""
        profilesExpanded=false
        model.startDownload()
    }
    private func downloadSelected() {
        let ids = Array(selection)
        selection = []
        model.chooseDownloads(ids)
    }
    private func updateSelection(_ ids: [UInt32]) {
        selection.formIntersection(Set(ids))
        if !ownerFilter.isEmpty && !owners.contains(ownerFilter) { ownerFilter = "" }
    }

    var body: some View {
        NavigationStack {
            downloadList
                .safeAreaInset(edge:.bottom,spacing:0) {
                    if experimentalLayout && model.downloading && model.downloadPhase == "select" {
                        downloadActionBar
                    }
                }
                .navigationTitle("Download Saves")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }.disabled(model.downloading)
                    }
                }
                .alert("Finish Data Transfer and reboot PS5?", isPresented: $confirmReboot) {
                    Button("Reboot PS5", role: .destructive) { model.endDownload(reboot: true) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This sends the desktop protocol's end-session command. The console may restart.")
                }
                .alert("Cancel transfer session?", isPresented: $confirmCancel) {
                    Button("Cancel session", role: .destructive) { model.cancel() }
                    Button("Keep session open", role: .cancel) {}
                } message: {
                    Text("Completed originals are preserved. If the PS5 is still in Data Transfer mode, restart it from the console before reconnecting.")
                }
                .onChange(of: entryIDs) { _, ids in updateSelection(ids) }
        }
        .interactiveDismissDisabled(model.downloading)
        .task {
            if model.showTransferFreeQueueNotice || (updates.previewsNonPriority && model.officialHostedQueue && !model.useLocalTransferOracle) {await model.refreshFreeQueue()}
        }
        .sheet(item:$accountEditor) { draft in
            AccountEditorView(draft:draft,model:model,allowDownloadSession:true)
        }
        .onChange(of:privacyMode) { _, enabled in
            if enabled {accountEditor=nil}
        }
    }

    private var downloadList: some View {
        List {
            Group {
            if (model.showTransferFreeQueueNotice || (updates.previewsNonPriority && model.officialHostedQueue && !model.useLocalTransferOracle)) && !model.downloading {
                Section {FreeQueueNotice(model:model)}
            }
            if canFinishSession && !experimentalLayout {finishSection}
            connectionSection
            if canFinishSession && !experimentalLayout {profileSection}
            if model.downloadPhase == "select" {
                filterSection
                saveGroups
                if !experimentalLayout {selectionSection}
            }
            if canFinishSession && experimentalLayout {profileSection}
            if !model.downloadedFiles.isEmpty && !model.downloading {
                Section { Button("Open downloaded saves", action: onSaves) }
            }
            }.listRowBackground(palette.card)
        }.garlicListBackground(palette.background)
    }
    private var connectionSection: some View {
        Section("PS5 download") {
            if experimentalLayout {
                HStack(alignment:.top,spacing:12) {
                    Image(systemName:canFinishSession ? "checkmark.circle.fill" : (model.downloading ? "arrow.down.circle" : "gamecontroller"))
                        .font(.title2).foregroundStyle(canFinishSession ? Color.green : (palette.button ?? Color.accentColor))
                        .accessibilityHidden(true)
                    Text(model.displayStatus(model.downloadStatus,privateMode:privacyMode))
                        .garlicFont(.subheadline).textSelection(.enabled)
                        .frame(maxWidth:.infinity,alignment:.leading)
                    if model.downloading && model.downloadPhase != "select" && model.downloadPhase != "finish" {
                        ProgressView().padding(.top,2)
                    }
                }.padding(.vertical,4)
                if canFinishSession {
                    Button {confirmReboot=true} label:{
                        Label("Finish and reboot PS5",systemImage:"arrow.clockwise")
                            .frame(maxWidth:.infinity,minHeight:44)
                    }.buttonStyle(.borderedProminent).tint(palette.button ?? Color.accentColor)
                }
            } else {
                Text(model.displayStatus(model.downloadStatus,privateMode:privacyMode)).textSelection(.enabled)
            }
            if !experimentalLayout && model.downloading && model.downloadPhase != "select" && model.downloadPhase != "finish" {
                ProgressView()
            }
            if !model.downloading {
                Picker("Console hardware ID", selection: $model.transferHardware) {
                    Text("3 (default)").tag(UInt32(3))
                    Text("1").tag(UInt32(1))
                    Text("2").tag(UInt32(2))
                }
                if experimentalLayout {
                    Button(action:start) {
                        Label("Connect and browse saves",systemImage:"arrow.down.circle")
                            .frame(maxWidth:.infinity,minHeight:44)
                    }.buttonStyle(.borderedProminent).tint(palette.button ?? Color.accentColor)
                        .disabled(!model.canDownload || model.transferFreeQueueBlocked)
                } else {
                    Button("Connect and browse saves", action: start).tint(palette.button ?? Color.accentColor).disabled(!model.canDownload || model.transferFreeQueueBlocked)
                }
                Text("Keep your device unlocked. The PS5 may ask you to briefly press its power button. Downloading does not overwrite console saves.").garlicFont(.caption)
            }
            if model.downloading && model.downloadPhase != "closing" {
                Button("Cancel session", role: .cancel) { confirmCancel = true }.buttonStyle(.borderless)
            }
        }
    }
    @ViewBuilder private var profileRows:some View {
            if model.downloadProfiles.isEmpty {
                Text("No profiles were returned by this PS5 catalogue.").garlicFont(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(Array(model.downloadProfiles.enumerated()),id:\.element.id) { index,profile in
                VStack(alignment:.leading,spacing:8) {
                    HStack {
                        VStack(alignment:.leading,spacing:4) {
                            Text(privacyMode ? "User \(index+1)" : profile.name).garlicFont(.headline)
                            if privacyMode {
                                Text("Account ID hidden").garlicFont(.caption).foregroundStyle(.secondary)
                            } else if let id=profile.accountID {
                                Text(id).font(.system(.subheadline,design:.monospaced)).textSelection(.enabled)
                            } else {
                                Text("Account ID unavailable").garlicFont(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if !privacyMode,let id=profile.accountID {
                            Button {
                                UIPasteboard.general.setItems([[UTType.plainText.identifier:id]],options:[.localOnly:true])
                            } label: {
                                Image(systemName:"doc.on.doc").frame(minWidth:44,minHeight:44).contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Copy Account ID")
                        }
                    }
                    if !privacyMode,let id=profile.accountID {
                        if let existing=model.psnAccounts.accounts.first(where:{$0.accountID==id}) {
                            Label("Saved as \(existing.name)",systemImage:"checkmark.circle.fill")
                                .garlicFont(.caption).foregroundStyle(.green)
                        } else {
                            Button {
                                accountEditor=AccountDraft(name:String(profile.name.prefix(80)),accountID:id)
                            } label: {
                                Label("Add to profile",systemImage:"person.crop.circle.badge.plus")
                            }
                            .buttonStyle(.borderless)
                            .disabled(!model.canSaveAccount(id:nil,allowDownloadSession:true))
                        }
                    }
                }
            }
    }
    private var profileSection: some View {
        Section {
            if experimentalLayout {
                DisclosureGroup(isExpanded:$profilesExpanded) {
                    profileRows
                } label:{
                    Label("PSN Profiles",systemImage:"person.2")
                }
            } else {
                profileRows
            }
        } header: {
            if !experimentalLayout {Text("PSN Profiles")}
        } footer: {
            if !privacyMode && (!experimentalLayout || profilesExpanded) {
                if model.downloadProfiles.contains(where:{$0.accountID==nil}) || model.downloadProfiles.isEmpty {
                    Text("If an Account ID is unavailable, browse again with that profile signed in on the PS5, or decrypt one of its saves to read its Account ID.")
                } else {
                    Text("Account IDs are shown in the format used by GarlicTransfer for Encrypt and Resign.")
                }
            }
        }
    }
    private var filterSection: some View {
        Section("Find saves") {
            Picker("Console user", selection: $ownerFilter) {
                Text("All users").tag("")
                ForEach(owners, id: \.self) { owner in
                    Text(privacyMode ? "User \((owners.firstIndex(of:owner) ?? 0)+1)" : ownerName(owner) + " · " + owner).tag(owner)
                }
            }
            TextField("Search game, PPSA or user",text:$search)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if visible.isEmpty {
                Text("No matching or remaining PS5 save entries.").foregroundStyle(.secondary)
            }
            let supportedIDs=Set(visible.filter{$0.size <= 512 * 1024 * 1024}.map(\.id))
            Button("Select all visible supported saves") {selection.formUnion(supportedIDs)}
                .disabled(supportedIDs.isEmpty || supportedIDs.isSubset(of:selection))
            if !selection.isEmpty { Button("Clear selection") { selection = [] } }
        }
    }
    private var saveGroups: some View {
        ForEach(visibleOwners, id: \.self) { owner in
            ownerSection(owner)
        }
    }
    private func ownerSection(_ owner: String) -> some View {
        Section {
            ForEach(entries(for: owner)) { entry in
                DownloadSaveRow(entry:entry,selected:selectionBinding(entry.id),experimentalLayout:experimentalLayout)
            }
        } header: {
            VStack(alignment:.leading,spacing:3) {
                Text(privacyMode ? "User \((owners.firstIndex(of:owner) ?? 0)+1)" : ownerName(owner) + " · " + owner)
                let total=entries(for:owner).reduce(0.0){$0+Double(max(0,$1.size))}
                Text("\(entries(for:owner).count) games · \(ByteCountFormatter.string(fromByteCount:Int64(min(total,Double(Int64.max/2))),countStyle:.binary)) visible").garlicFont(.caption)
                if experimentalLayout {
                    let ids=Set(entries(for:owner).filter{$0.size <= 512 * 1024 * 1024}.map(\.id))
                    let allSelected = !ids.isEmpty && ids.isSubset(of:selection)
                    Button {
                        if allSelected {selection.subtract(ids)}
                        else {selection.formUnion(ids)}
                    } label:{
                        Text(LocalizedStringKey(allSelected ? "Deselect all" : "Select all"))
                    }.buttonStyle(.borderless).disabled(ids.isEmpty)
                }
            }
        }
    }
    private var selectionSection: some View {
        Section("Download session") {
            Button("Download \(selection.count) selected", action: downloadSelected).tint(palette.button ?? Color.accentColor).disabled(selection.isEmpty)
            if !selection.isEmpty {
                Text(model.localized("Selected size: ")+ByteCountFormatter.string(fromByteCount:Int64(selectedBytes),countStyle:.binary)).garlicFont(.caption).foregroundStyle(.secondary)
            }
            Text("Select saves across different users. You can download more without reopening the connection.").garlicFont(.caption)
        }
    }
    private var downloadActionBar:some View {
        VStack(spacing:8) {
            if !selection.isEmpty {
                Text(model.localized("Selected size: ")+ByteCountFormatter.string(fromByteCount:Int64(selectedBytes),countStyle:.binary))
                    .garlicFont(.caption).foregroundStyle(.secondary)
            }
            Button(action:downloadSelected) {
                Label("Download \(selection.count) selected",systemImage:"arrow.down.circle")
                    .frame(maxWidth:.infinity,minHeight:44)
            }.buttonStyle(.borderedProminent).tint(palette.button ?? Color.accentColor)
                .disabled(selection.isEmpty)
        }
        .padding(.horizontal,20).padding(.vertical,10)
        .background(.regularMaterial)
    }
    private var finishSection: some View {
        Section("Finish session") {
            Button("Finish and reboot PS5") { confirmReboot = true }
        }
    }
}

@MainActor private struct DownloadSaveRow: View {
    let entry: ConsoleSaveEntry
    @Binding var selected: Bool
    let experimentalLayout:Bool
    private var details: String {
        let mib = Double(entry.size) / 1048576.0
        let size = mib.formatted(.number.precision(.fractionLength(1)))
        return entry.titleID + " · " + size + " MiB"
    }
    private var rowText:some View {
        VStack(alignment:.leading,spacing:4) {
            Text(entry.title).garlicFont(.headline)
            Text(details).garlicFont(.caption).foregroundStyle(.secondary)
        }
    }
    var body:some View {
        Group {
            if experimentalLayout {
                Button {selected.toggle()} label:{
                    HStack(spacing:12) {
                        Image(systemName:selected ? "checkmark.circle.fill" : "circle")
                            .font(.title2).foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            .accessibilityHidden(true)
                        rowText.foregroundStyle(Color.primary)
                        Spacer(minLength:0)
                    }.frame(minHeight:44).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
            } else {
                Toggle(isOn:$selected) {rowText}
            }
        }.disabled(entry.size > 512 * 1024 * 1024)
    }
}

// Public queue capacity is safe to display in Privacy Mode.
@MainActor struct FreeQueueNotice:View {
    @ObservedObject private var updates=UpdateMonitor.shared
    private var displayFull:Bool {model.freeQueueFull || (updates.previewsNonPriority && model.officialHostedQueue && model.freeQueueCapacityBlocked)}
    @ObservedObject var model:Model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var count:Int? {model.freeQueueCount ?? model.lastFreeQueueCount}
    private var current:Bool {(model.freeQueueCount != nil || model.freeQueueClosed != nil) && !model.freeQueueRefreshFailed}
    // Use the existing near-capacity polling boundary for presentation only.
    // This does not change admission, transfer preflight or priority policy.
    private var highTraffic:Bool {current && (model.freeQueueCount.map{$0>=FreeQueuePolicy.highTrafficThreshold} ?? false)}
    private var titleKey:String {
        if displayFull {return model.freeQueueClosed == true ? "Free queue closed" : "Free queue is full"}
        if !current {return model.freeQueueRefreshing && count==nil ? "Checking queue…" : "Free queue status unavailable"}
        return highTraffic ? "High traffic" : "Queue available"
    }
    private var symbol:String {
        if displayFull {return "exclamationmark.triangle.fill"}
        if !current {return "clock"}
        return highTraffic ? "clock.fill" : "checkmark.circle.fill"
    }
    private var statusColor:Color {
        if displayFull {return .orange}
        if !current {return .secondary}
        return highTraffic ? .yellow : .green
    }
    private var messageKey:String {
        if displayFull {return "New free jobs are paused. Your saves and accepted jobs are kept."}
        if !current {return count==nil ? "Free queue count unavailable" : "Queue data may be out of date"}
        return highTraffic ? "Jobs may take longer than usual." : "Space is available for new free jobs."
    }
    private var queueTitle:some View {
        HStack(alignment:.firstTextBaseline,spacing:6) {
            Image(systemName:symbol).accessibilityHidden(true)
            Text(LocalizedStringKey(titleKey)).fixedSize(horizontal:false,vertical:true)
        }
        .garlicFont(.subheadline,weight:.semibold)
        .foregroundStyle(statusColor)
    }
    private var queueCount:some View {
        Text(verbatim:count.map{"\($0)/\(FreeQueuePolicy.limit)"} ?? "—/\(FreeQueuePolicy.limit)")
            .garlicFont(.subheadline,weight:.semibold).monospacedDigit()
            .foregroundStyle(current ? Color.primary : Color.secondary)
            .contentTransition(.numericText()).animation(.easeInOut(duration:0.25),value:count)
            .fixedSize(horizontal:true,vertical:true)
            .accessibilityLabel(count.map{Text("\($0) / \(FreeQueuePolicy.limit) jobs queued")} ?? Text("Free queue count unavailable"))
    }
    private var priorityLink:some View {
        Link("Get Priority",destination:URL(string:"https://garlicsaves.com/donate/priority")!)
            .garlicFont(.caption,weight:.medium)
            .foregroundStyle(Color.accentColor)
            .frame(minHeight:44)
    }
    private var refreshButton:some View {
        Button {Task{await model.refreshFreeQueue(force:true)}} label:{
            Group {
                if model.freeQueueRefreshing {ProgressView().controlSize(.small)}
                else {Image(systemName:"arrow.clockwise").garlicFont(.caption)}
            }
            .frame(width:44,height:44).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.secondary)
            .disabled(model.freeQueueRefreshing).accessibilityLabel(Text(model.freeQueueRefreshing ? "Checking queue…" : "Refresh queue"))
    }
    private var description:some View {
        VStack(alignment:.leading,spacing:3) {
            Text(LocalizedStringKey(messageKey))
            if displayFull && !current {Text("Queue data may be out of date")}
        }
        .garlicFont(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal:false,vertical:true)
    }
    var body:some View {
        // Keep intrinsic sizing in both List and ScrollView and stack the
        // header at accessibility text sizes.
        VStack(alignment:.leading,spacing:4) {
            HStack(alignment:.center,spacing:6) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment:.leading,spacing:3) {
                        queueTitle
                        queueCount
                    }.frame(maxWidth:.infinity,alignment:.leading)
                } else {
                    queueTitle.layoutPriority(1)
                    Spacer(minLength:2)
                    queueCount
                }
                refreshButton
            }
            if let count {
                ProgressView(value:Double(min(count,FreeQueuePolicy.limit)),total:Double(FreeQueuePolicy.limit))
                    .tint(current ? statusColor : Color.secondary)
                    .animation(.easeInOut(duration:0.25),value:count)
                    .accessibilityHidden(true)
            }
            if displayFull {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment:.leading,spacing:2) {
                        description
                        priorityLink
                    }
                } else {
                    HStack(alignment:.center,spacing:12) {
                        description.frame(maxWidth:.infinity,alignment:.leading)
                        priorityLink.fixedSize(horizontal:true,vertical:false)
                            .layoutPriority(1)
                    }
                }
            } else {
                description
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
    }
}
