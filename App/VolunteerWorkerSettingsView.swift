import SwiftUI
import UIKit
import UniformTypeIdentifiers
import SafariServices
import GarlicCore

@MainActor struct VolunteerWorkerSettingsView:View {
    @Environment(\.garlicScreenPalette) private var palette
    @AppStorage("privacyMode") private var privacyMode=false
    @ObservedObject var model:Model
    @State private var startTarget:LocalJBConfiguration?
    @State private var stopTarget:VolunteerWorkerReceipt?
    @State private var clearTarget:VolunteerWorkerReceipt?
    @State private var askStart=false
    @State private var askStop=false
    @State private var askClear=false
    @State private var latestPayload:VolunteerWorkerRelease.Payload?
    @State private var checkingPayload=true
    @State private var payloadCheckFailed=false
    private func refreshPayloadVersion()async {
        checkingPayload=true;payloadCheckFailed=false
        defer{checkingPayload=false}
        do {
            let release=try await LocalJBSession.latestVolunteerRelease()
            if !Task.isCancelled {latestPayload=release}
        } catch {
            if !Task.isCancelled {payloadCheckFailed=true}
        }
    }
    var body:some View {
        List {
            Group {
                Section("Contribute as a Worker") {
                    Text("Volunteer your own jailbroken PS5 to process GarlicSaves community jobs.")
                    LabeledContent("Official payload") {
                        HStack(spacing:8) {
                            Text(latestPayload?.version ?? VolunteerWorkerRelease.version)
                                .foregroundStyle(latestPayload != nil && !payloadCheckFailed && !checkingPayload ? Color.green : Color.secondary)
                            if checkingPayload {ProgressView().controlSize(.small)}
                            else {
                                Button {Task{await refreshPayloadVersion()}} label:{Image(systemName:"arrow.clockwise")}
                                    .buttonStyle(.borderless).accessibilityLabel(Text("Check for Updates"))
                            }
                        }
                    }
                    if latestPayload == nil {
                        Text("Minimum supported version").garlicFont(.caption).foregroundStyle(.secondary)
                    }
                    if payloadCheckFailed {
                        Text("Latest version unavailable").garlicFont(.caption).foregroundStyle(.secondary)
                    }
                    Text("The latest stable worker is downloaded at each approved launch. Running workers are not restarted automatically.").garlicFont(.caption).foregroundStyle(.secondary)
                    Link("Official worker source",destination:URL(string:"https://github.com/earthonion/garlic-worker")!)
                    Link("GarlicSaves contribution guide",destination:URL(string:"https://garlicsaves.com/contribute")!)
                    DisclosureGroup("Worker setup") {
                        Text("1. Start the payload loader and FTP server on your jailbroken PS5.")
                        Text("2. Generate a volunteer worker key on GarlicSaves.")
                        Text("3. Open Worker configuration to set up FTP or export settings for manual setup.")
                        Text("4. Start the volunteer worker and confirm consent. Check your PS5 notification and GarlicSaves contribution page.")
                        Text("For lower resource use, try a polling interval of 60 or 120 seconds. The worker stops when the console shuts down or enters rest mode. Automatic startup is optional and must be configured on your PS5.")
                    }.garlicFont(.caption)
                }
                Section("Worker configuration") {
                    NavigationLink {LocalJBWorkerSettingsView(model:model,volunteerSetup:true)} label:{
                        Label("Configure JB PS5",systemImage:"network")
                    }
                    NavigationLink {VolunteerWorkerConfigurationView(model:model)} label:{
                        Label("Volunteer worker configuration",systemImage:"slider.horizontal.3")
                    }
                }
                Section("Worker controls") {
                    LabeledContent("Selected console",value:privacyMode ? model.localized("Hidden in Privacy mode") : (model.volunteerReceipt?.ip ?? model.localConfig?.ip ?? model.localized("Not configured")))
                    if model.volunteerMayBeRunning {
                        if model.volunteerReceipt?.stopRequested == true {
                            Label("Volunteer session pending shutdown confirmation",systemImage:"exclamationmark.circle").foregroundStyle(.orange)
                        } else if model.volunteerReceipt?.delivered == true {
                            Label("Worker payload sent",systemImage:"checkmark.circle").foregroundStyle(.green)
                        } else {
                            Label("Worker launch not confirmed",systemImage:"info.circle").foregroundStyle(.secondary)
                        }
                        if let reachable=model.volunteerPortReachable {
                            Label(reachable ? "Worker port reachable." : "Emergency stop port refused the connection.",systemImage:reachable ? "checkmark.circle" : "info.circle")
                                .foregroundStyle(reachable ? Color.green : Color.secondary)
                                .garlicFont(.caption)
                        }
                        Button("Check worker port"){model.checkVolunteer()}.disabled(!model.canInspectLocalWorker)
                        Button("Emergency stop worker",role:.destructive){stopTarget=model.volunteerReceipt;askStop=true}.disabled(!model.canStopVolunteer)
                        Button("Confirm worker stopped"){clearTarget=model.volunteerReceipt;askClear=true}.disabled(!model.canInspectLocalWorker)
                        Text("Personal local operations and transfers to this PS5 are blocked until you confirm the worker has stopped. A reachable port does not verify server connection, worker identity, or active jobs.")
                            .garlicFont(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("Start volunteer worker"){startTarget=model.localConfig;askStart=startTarget != nil}.disabled(!model.canStartVolunteer)
                        if model.localConfig==nil {Text("Configure your own JB PS5 in Oracle settings first.")}
                        else if model.localConfig?.loaderPort != VolunteerWorkerRelease.loaderPort {Text("Set the payload listener port to 9021 in JB worker settings.")}
                        if model.useLocalWorker || model.useLocalTransferOracle {Text("Select remote save processing and remote transfer Oracle first. Stop the personal local helper before starting.")}
                    }
                    if model.busy {ProgressView()}
                    Text(model.localized(privacyMode ? "Hidden in Privacy mode" : model.volunteerStatus)).garlicFont(.caption).foregroundStyle(.secondary)
                }
                Section {
                    NavigationLink {VolunteerWorkerLogView(model:model)} label:{
                        Label("Volunteer Worker Logs",systemImage:"terminal")
                    }
                    NavigationLink {WorkerLiveLogView(model:model)} label:{
                        Label("Live Worker Logs",systemImage:"waveform.path")
                    }
                }
                Section("Before contributing") {
                    Text("Use a trusted private network. Check that your PS5 uses the GarlicSaves server, port 8088 for emergency stop and compatible firmware. The loader uses port 9021. Never expose these ports to the internet.")
                    Text("The worker uses HTTP by default. Emergency stop has no authentication and can interrupt active jobs. Stop the worker on your PS5 after jobs finish when possible. Closing this app does not stop the worker.")
                }
            }.listRowBackground(palette.card)
        }.garlicListBackground(palette.background).navigationTitle("Contribute as a Worker")
        .task {await refreshPayloadVersion()}
        .confirmationDialog("Start the official volunteer worker?",isPresented:$askStart,titleVisibility:.visible) {
            Button("I agree to start the worker"){if let startTarget{model.startVolunteer(confirmed:startTarget)};startTarget=nil}
            Button("Cancel",role:.cancel){startTarget=nil}
        }message:{
            Text("Only use your own jailbroken PS5. Make sure the worker is configured for GarlicSaves and any personal or volunteer workers are stopped. By agreeing, you allow other users' jobs to use your console, network, storage and electricity. The app sends the verified official payload to port 9021. The worker can keep running after you close the app.")
        }
        .confirmationDialog("Emergency stop volunteer worker?",isPresented:$askStop,titleVisibility:.visible) {
            Button("Send emergency stop",role:.destructive){if let stopTarget{model.stopVolunteer(confirmed:stopTarget)};stopTarget=nil}
            Button("Cancel",role:.cancel){stopTarget=nil}
        }message:{
            Text("Confirm the official worker is still running on your selected PS5 and no other service uses port 8088. This sends the upstream unauthenticated kill command, which can interrupt active jobs. There is no shutdown acknowledgement. Stop normally on the console if possible.")
        }
        .confirmationDialog("Confirm the worker has stopped?",isPresented:$askClear,titleVisibility:.visible) {
            Button("I verified it stopped"){if let clearTarget{model.confirmVolunteerStopped(confirmed:clearTarget)};clearTarget=nil}
            Button("Cancel",role:.cancel){clearTarget=nil}
        }message:{
            Text("Confirm on your PS5 that the worker has stopped. The app also checks that the emergency stop port refuses connections before clearing the session. This does not stop the worker.")
        }
    }
}

@MainActor private struct VolunteerWorkerLogView:View {
    @Environment(\.garlicScreenPalette) private var palette
    @AppStorage("privacyMode") private var privacyMode=false
    @ObservedObject var model:Model
    @State private var confirmClear=false
    private var report:String {model.privateReport(model.volunteerLogReport,enabled:privacyMode)}
    private func color(_ category:String)->Color {
        switch category {
        case "Volunteer worker success": return .green
        case "Volunteer worker warning": return .orange
        case "Volunteer worker error": return .red
        default: return .primary
        }
    }
    var body:some View {
        List {
            Section {
                if model.volunteerLogs.isEmpty {Text("No log entries yet.").foregroundStyle(.secondary)}
                ForEach(model.volunteerLogs.reversed()) {line in
                    Text(model.privateReport(line.localizedText(language:model.uiLanguage),enabled:privacyMode))
                        .font(.system(.caption,design:.monospaced))
                        .foregroundStyle(color(line.category))
                        .textSelection(.enabled)
                }
                if model.volunteerLogStorageError {Text("Volunteer worker logs could not be saved or loaded.").foregroundStyle(.orange)}
            }.listRowBackground(palette.card)
            Section {
                Button {UIPasteboard.general.string=report} label:{Label("Copy Logs",systemImage:"doc.on.doc")}
                    .disabled(model.volunteerLogs.isEmpty)
                ShareLink(item:DiagnosticTextExport(text:report,filename:"GarlicTransfer-volunteer-worker-log.txt"),preview:SharePreview("GarlicTransfer-volunteer-worker-log.txt")){Label("Export Logs",systemImage:"square.and.arrow.up")}
                    .disabled(model.volunteerLogs.isEmpty)
                Button("Clear Logs",role:.destructive){confirmClear=true}
                    .disabled(model.volunteerLogs.isEmpty && !model.volunteerLogStorageError)
            } footer:{
                Text("Review logs before sharing. Keys and common identifiers are redacted, error messages may contain other personal details.")
            }.listRowBackground(palette.card)
        }
        .garlicListBackground(palette.background)
        .navigationTitle("Volunteer Worker Logs")
        .confirmationDialog("Clear diagnostic history?",isPresented:$confirmClear){
            Button("Clear log",role:.destructive){model.clearVolunteerLogs()}
        }
    }
}

private struct VolunteerConfigDocument:FileDocument {
    static var readableContentTypes:[UTType] {[UTType(filenameExtension:"ini") ?? .plainText]}
    var content:String
    init(content:String){self.content=content}
    init(configuration:ReadConfiguration)throws {
        guard let data=configuration.file.regularFileContents,
              let text=String(data:data,encoding:.utf8) else{throw CocoaError(.fileReadCorruptFile)}
        content=text
    }
    func fileWrapper(configuration:WriteConfiguration)throws->FileWrapper {
        FileWrapper(regularFileWithContents:Data(content.utf8))
    }
}
@MainActor private struct VolunteerWorkerConfigurationView:View {
    @Environment(\.garlicScreenPalette) private var palette
    @ObservedObject var model:Model
    @AppStorage("volunteerConfigPollInterval") private var pollInterval=60
    @AppStorage("volunteerConfigHTTPWorkers") private var httpWorkers=1
    @State private var confirmExport=false
    @State private var exporting=false
    @State private var document=VolunteerConfigDocument(content:"")
    @State private var exportError=false
    @AppStorage("volunteerFTPEnabled") private var ftpEnabled=false
    @AppStorage("volunteerFTPPort") private var ftpPort=2121
    @State private var ftpTarget:LocalJBConfiguration?
    @State private var ftpConfirmedPort:UInt16?
    @State private var ftpDraft:VolunteerWorkerConfig?
    @State private var askFTP=false
    @State private var workerKey=""
    @State private var ftpConfirmedKey:String?
    @State private var replacingKey=false
    @State private var showKeyPage=false
    @State private var showSetupGuide=true
    @State private var showConfigEditor=false
    @State private var editedConfigText=""
    private var validatedEdit:VolunteerWorkerConfig? {try? VolunteerWorkerConfig.editedSettings(editedConfigText)}
    private var validFTPPort:UInt16? {
        guard let port=UInt16(exactly:ftpPort),port>0,![9021,9022,9023,9024,8088,9089].contains(ftpPort) else{return nil}
        return port
    }
    private func requestFTP(apply:Bool,newKey:Bool=false) {
        guard ftpEnabled,model.canConfigureVolunteerFTP,let target=model.localConfig,let port=validFTPPort else{return}
        guard !newKey || (model.canStartVolunteer && VolunteerWorkerConfig.validWorkerKey(workerKey)) else{return}
        ftpTarget=target;ftpConfirmedPort=port;ftpDraft=apply ? config : nil
        ftpConfirmedKey=newKey ? workerKey : nil
        replacingKey=newKey
        askFTP=true
    }
    private var config:VolunteerWorkerConfig {VolunteerWorkerConfig(pollInterval:pollInterval,httpWorkers:httpWorkers)}
    private var blocked:Bool {model.busy}
    private var ftpBlockReason:String? {
        if !model.canInspectLocalWorker {return "Wait for active work or console discovery to finish."}
        if model.localConfig==nil {return "Select your PS5 and confirm its firmware in Configure JB PS5 first."}
        if model.localConfig?.loaderPort != VolunteerWorkerRelease.loaderPort {return "Set the payload listener port to 9021 in JB worker settings."}
        if model.useLocalWorker || model.useLocalTransferOracle {return "Select remote save processing and remote transfer Oracle first. Stop the personal local helper before starting."}
        if model.volunteerMayBeRunning && !model.canConfigureVolunteerFTP {return "The recorded worker session could not be matched to this PS5. Confirm shutdown before changing its configuration."}
        if !model.canConfigureVolunteerFTP {return "Finish any pending transfer review and resolve queue errors before continuing."}
        if validFTPPort==nil {return "Enter a valid FTP server port."}
        return nil
    }
    var body:some View {
        List {
            Group {
                Section("Worker configuration") {
                    LabeledContent("Configuration file",value:"/data/garlic/config.ini")
                    LabeledContent("Server",value:"garlicsaves.com:80")
                    LabeledContent("Connection mode",value:"HTTP")
                    LabeledContent("Kill-switch port",value:"8088")
                    Text("Draft settings are saved on this device until applied.").garlicFont(.caption).foregroundStyle(.secondary)
                    Stepper(value:$pollInterval,in:1...600,step:1) {
                        LabeledContent("Polling interval (seconds)",value:String(config.pollInterval))
                    }.disabled(blocked)
                    Stepper(value:$httpWorkers,in:1...8) {
                        LabeledContent("HTTP concurrent workers",value:String(config.httpWorkers))
                    }.disabled(blocked)
                    Button("Restore worker defaults"){pollInterval=60;httpWorkers=1}.disabled(blocked)
                    Button {showKeyPage=true} label:{
                        Label("Generate volunteer worker key",systemImage:"key")
                    }.disabled(blocked)
                    Text("Sign in on the official GarlicSaves page, generate a key and copy it before closing the page.").garlicFont(.caption).foregroundStyle(.secondary)
                }
                Section("FTP configuration (Experimental)") {
                    Toggle("Enable experimental FTP",isOn:$ftpEnabled).disabled(blocked)
                    if let reason=ftpBlockReason {
                        Label(model.localized(reason),systemImage:"info.circle")
                            .garlicFont(.caption).foregroundStyle(.secondary)
                    }
                    if model.volunteerMayBeRunning {
                        Text("You can edit the configuration while the worker is running. Changes take effect the next time it starts.").garlicFont(.caption).foregroundStyle(.secondary)
                    }
                    if ftpEnabled {
                        if !model.volunteerMayBeRunning {
                        SecureField("Volunteer worker key",text:$workerKey)
                            .textContentType(.none).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .disabled(blocked)
                        Text("Generate a separate worker key on GarlicSaves and paste it here for first-time setup. Do not use your personal API key.").garlicFont(.caption).foregroundStyle(.secondary)
                        Button("Set up worker on PS5"){requestFTP(apply:true,newKey:true)}
                            .disabled(!model.canStartVolunteer || validFTPPort==nil || !VolunteerWorkerConfig.validWorkerKey(workerKey))
                        if ftpBlockReason==nil && !VolunteerWorkerConfig.validWorkerKey(workerKey) {
                            Text("Paste your volunteer worker key to enable first-time setup.").garlicFont(.caption).foregroundStyle(.secondary)
                        }
                        } else {
                            Text("Stop the worker and confirm shutdown before replacing its worker key.").garlicFont(.caption).foregroundStyle(.secondary)
                        }
                        Text("Start an FTP server on your own PS5. FTP is unencrypted. Use only a trusted private network.").garlicFont(.caption).foregroundStyle(.secondary)
                        LabeledContent("FTP port") {
                            TextField("2121",value:$ftpPort,format:.number.grouping(.never)).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                        }.disabled(blocked)
                        Text("Start an FTP server on your PS5 before reading or applying configuration. Enter the port shown by your FTP server. 2121 is only the default in this app. If the port is not listening, check that the FTP server is running and the port is correct.").garlicFont(.caption).foregroundStyle(.secondary)
                        Button("Read configuration"){requestFTP(apply:false)}
                            .disabled(!model.canConfigureVolunteerFTP || validFTPPort==nil)
                        Button("Apply to PS5"){requestFTP(apply:true)}
                            .disabled(!model.canConfigureVolunteerFTP || validFTPPort==nil)
                        if !model.volunteerFTPStatus.isEmpty {
                            Text(model.localized(model.volunteerFTPStatus)).garlicFont(.caption).foregroundStyle(.secondary)
                        }
                        if let verified=model.volunteerFTPSettings {
                            LabeledContent("Last verified polling interval",value:String(verified.pollInterval))
                            LabeledContent("Last verified HTTP workers",value:String(verified.httpWorkers))
                            if config != verified {
                                Text("Your draft differs from the last verified PS5 settings. Tap Apply to PS5 to save it.").garlicFont(.caption).foregroundStyle(.orange)
                            }
                        }
                        Text("Configuration backups are stored in /data/garlic/backups. They may contain your worker key. Keep them private. Changes take effect on the next worker launch.").garlicFont(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Configuration export") {
                    Text(config.settingsText).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                    Button {
                        editedConfigText=config.settingsText
                        showConfigEditor=true
                    } label:{
                        Label("Edit configuration",systemImage:"pencil")
                    }.disabled(blocked)
                    Button {UIPasteboard.general.string=config.settingsText} label:{
                        Label("Copy configuration",systemImage:"doc.on.doc")
                    }.disabled(blocked)
                    Button {confirmExport=true} label:{
                        Label("Export configuration",systemImage:"square.and.arrow.up")
                    }.disabled(blocked)
                    if exportError {Text("Could not export worker configuration.").foregroundStyle(.red)}
                    Link("Official configuration source",destination:URL(string:"https://github.com/earthonion/garlic-worker/blob/v1.7.5/src/config.c")!)
                    DisclosureGroup("How to set up your worker",isExpanded:$showSetupGuide) {
                        VStack(alignment:.leading,spacing:12) {
                            Text("1. Prepare your PS5").fontWeight(.semibold)
                            Text("Start your jailbreak and payload loader on port 9021. Start an FTP server on your PS5 and note its port. Select your console in Configure JB PS5. Stop any existing workers first.")
                            Text("2. Get your worker key").fontWeight(.semibold)
                            Text("Tap Generate volunteer worker key, sign in, enter a name such as My PS5 and generate a key. Copy the key while it is visible. Do not use your personal API key.")
                            Text("3. Set up through the app").fontWeight(.semibold)
                            Text("Enable experimental FTP, enter the FTP port shown on your PS5 and paste the key into Volunteer worker key. Tap Set up worker on PS5 and approve the request. Wait for the configuration to be verified.")
                            Text("4. Start contributing").fontWeight(.semibold)
                            Text("Return to Contribute as a Worker, tap Start volunteer worker and agree to the consent prompt. Check the PS5 notification and the official contribution page. The app logs delivery but cannot confirm server acceptance.")
                            Text("Manual setup if FTP fails").fontWeight(.semibold)
                            Text("Copy the full config from the GarlicSaves website or use the exported settings with your generated worker key. Back up any existing config. Use an FTP client to save config.ini in /data/garlic/ on your PS5. Then start the worker from the app.")
                            Text("Keep your key private. Use a trusted local network. Start with a polling interval of 25 seconds and 4 HTTP concurrent workers.").foregroundStyle(.secondary)
                        }.garlicFont(.caption)
                    }
                }
            }.listRowBackground(palette.card)
        }
        .garlicListBackground(palette.background)
        .navigationTitle("Volunteer worker configuration")
        .sheet(isPresented:$showKeyPage) {VolunteerKeyBrowser().ignoresSafeArea()}
        .sheet(isPresented:$showConfigEditor,onDismiss:{editedConfigText=""}) {
            NavigationStack {
                List {
                    Section {
                        TextEditor(text:$editedConfigText)
                            .font(.system(.body,design:.monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .frame(minHeight:240)
                            .disabled(blocked)
                        Button("Restore worker defaults"){editedConfigText=VolunteerWorkerConfig().settingsText}.disabled(blocked)
                    } footer:{
                        Text("Polling interval must be 1 to 600 seconds and HTTP workers must be 1 to 8. Server, HTTP mode and emergency stop port stay fixed. Enter worker keys only in the secure key field. Other settings are not supported in this editor.")
                    }.listRowBackground(palette.card)
                    if validatedEdit==nil {
                        Section {
                            Label("Check the configuration. Unsupported settings, duplicate keys or invalid values cannot be saved.",systemImage:"exclamationmark.circle").foregroundStyle(.orange)
                        }.listRowBackground(palette.card)
                    }
                }
                .garlicListBackground(palette.background)
                .navigationTitle("Edit configuration")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) {
                        Button("Cancel"){showConfigEditor=false}
                    }
                    ToolbarItem(placement:.confirmationAction) {
                        Button("Save") {
                            guard !blocked,let edited=validatedEdit else{return}
                            pollInterval=edited.pollInterval
                            httpWorkers=edited.httpWorkers
                            showConfigEditor=false
                        }.disabled(blocked || validatedEdit==nil)
                    }
                }
            }
        }
        .confirmationDialog("Export worker configuration?",isPresented:$confirmExport,titleVisibility:.visible) {
            Button("I understand. Export settings") {
                guard !blocked else{return}
                document=VolunteerConfigDocument(content:config.settingsText)
                exporting=true
            }
            Button("Cancel",role:.cancel){}
        } message:{
            Text("This exports settings only. It does not apply them or start the worker. Preserve the existing worker key.")
        }
        .onChange(of:model.volunteerFTPRevision){_,_ in
            if let loaded=model.volunteerFTPSettings {pollInterval=loaded.pollInterval;httpWorkers=loaded.httpWorkers}
        }
        .confirmationDialog("Connect to PS5 using FTP?",isPresented:$askFTP,titleVisibility:.visible) {
            Button(replacingKey ? "I agree to set up the worker" : (ftpDraft==nil ? "I agree to read the configuration" : "I agree to apply the configuration")){
                if ftpEnabled,let target=ftpTarget,let port=ftpConfirmedPort {
                    model.configureVolunteerFTP(confirmed:target,port:port,settings:ftpDraft,workerKey:ftpConfirmedKey)
                }
                if replacingKey {workerKey=""}
                ftpTarget=nil;ftpConfirmedPort=nil;ftpDraft=nil;ftpConfirmedKey=nil;replacingKey=false
            }
            Button("Cancel",role:.cancel){ftpTarget=nil;ftpConfirmedPort=nil;ftpDraft=nil;ftpConfirmedKey=nil;replacingKey=false}
        } message:{
            if replacingKey {
                Text("Confirm this is your PS5 and all workers are stopped. FTP will create the configuration or back up and update the existing one with your new worker key. The key travels over unencrypted FTP. This does not start the worker.")
            } else if model.volunteerMayBeRunning {
                if ftpDraft==nil {
                    Text("Confirm this is your PS5. FTP will read the existing configuration over your private network without stopping the worker.")
                } else {
                    Text("Confirm this is your PS5. FTP will back up, save and verify the configuration. Changes take effect on the next worker launch. The worker will not be stopped or restarted.")
                }
            } else if ftpDraft==nil {
                Text("Confirm this is your PS5 and all workers are stopped. FTP will read the existing configuration over your private network.")
            } else {
                Text("Confirm this is your PS5 and all workers are stopped. FTP will back up the existing configuration, apply the draft and read it back. It will not start the worker.")
            }
        }
        .fileExporter(isPresented:$exporting,document:document,contentType:VolunteerConfigDocument.readableContentTypes[0],defaultFilename:"garlic-worker-settings.ini"){result in
            if case .failure = result {exportError=true} else {exportError=false}
        }
    }
}

@MainActor private struct VolunteerKeyBrowser:UIViewControllerRepresentable {
    func makeUIViewController(context:Context)->SFSafariViewController {
        let browser=SFSafariViewController(url:URL(string:"https://garlicsaves.com/contribute")!)
        browser.dismissButtonStyle = .done
        return browser
    }
    func updateUIViewController(_ uiViewController:SFSafariViewController,context:Context) {}
}
