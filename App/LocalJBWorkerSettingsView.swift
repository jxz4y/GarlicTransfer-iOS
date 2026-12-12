import SwiftUI
import UIKit
import Darwin
import GarlicCore

@MainActor struct LocalJBWorkerSettingsView:View {
    @Environment(\.garlicScreenPalette) private var palette
    @AppStorage("privacyMode") private var privacyMode=false
    @ObservedObject var model:Model
    var volunteerSetup=false
    @AppStorage("maximumJBFirmware") private var limit=JBFirmware.defaultLimit
    @AppStorage("localJBWorkerIP") private var savedIP=""
    @AppStorage("localJBWorkerHostID") private var savedHostID=""
    @AppStorage("localJBWorkerFirmware") private var savedFirmware=""
    @AppStorage("localJBWorkerManual") private var savedManual=false
    @AppStorage("localJBWorkerReportedFirmware") private var savedReportedFirmware=""
    @AppStorage("localJBExperimentalHelper") private var experimentalHelper=true
    @AppStorage("localJBReuseOriginalCow") private var reuseOriginalCow=false
    @State private var detectedFirmwares:[String:String]=[:]
    @State private var manualFirmware=""
    @State private var checks:[LocalJBPortResult]=[]
    @State private var detailedChecks:[DiagnosticCheck]=[]
    @State private var checkedAt:Date?
    @Environment(\.openURL) private var openURL
    @State private var discoveryScope=UUID()
    @State private var confirmDirect=false
    @State private var confirmStart=false
    @State private var testedIP=""
    @State private var draft=""
    @State private var manualIP=""
    @State private var results:[LocatedConsole]=[]
    @State private var workerAddresses:[String]=[]
    @State private var locating=false
    @State private var discoveryRows:[DiagnosticCheck]=[]
    @State private var running=false
    @State private var message=""
    @AppStorage("localJBAutoDeploy") private var autoDeploy=true
    @AppStorage("localJBStopAfterWork") private var autoStop=false
    @AppStorage("localJBLoaderPort") private var loaderPort=9021
    private var blocked:Bool {running || !model.canConfigureLocalWorker}
    private var inspectionBlocked:Bool {running || !model.canInspectLocalWorker}
    private var listenerOnly:Bool {
        checks.contains{$0.service=="Payload listener" && $0.passed} &&
        checks.contains{$0.service=="Local worker" && !$0.passed}
    }
    private var startupMatchesSelection:Bool {
        guard let config=model.localConfig,!testedIP.isEmpty,config.ip==testedIP else{return false}
        let entered=manualIP.trimmingCharacters(in:.whitespacesAndNewlines)
        guard entered.isEmpty || entered==testedIP else{return false}
        return !detailedChecks.contains{$0.state=="Fail" && ["Reported firmware","Worker-reported firmware","Saved console identity","Entered firmware eligibility","Bundled helper"].contains($0.title)}
    }
    private func confirmedFirmware(for ip:String)->String? {
        guard savedManual,savedIP==ip,JBFirmware.eligible(savedFirmware,limit:limit) else{return nil}
        return JBFirmware(savedFirmware)?.description
    }
    private func workerFirmwareLabel(for ip:String)->String {
        if let firmware=confirmedFirmware(for:ip) {
            return (privacyMode ? "Hidden" : ip)+" · Firmware "+firmware+(savedReportedFirmware==firmware ? " — Worker reported" : " — User confirmed")
        }
        if let firmware=detectedFirmwares[ip] {return (privacyMode ? "Hidden" : ip)+" · Firmware "+firmware+" — Worker reported"}
        return (privacyMode ? "Hidden" : ip)+" · Firmware confirmation required"
    }
    private var readyCheck:DiagnosticCheck? {
        guard startupMatchesSelection,let config=model.localConfig else{return nil}
        let entered=manualFirmware.trimmingCharacters(in:.whitespacesAndNewlines)
        guard entered.isEmpty || JBFirmware(entered)?.description==JBFirmware(savedFirmware)?.description else{return nil}
        guard config.manual || detailedChecks.contains(where:{$0.title=="Sony UDP discovery" && $0.state=="Pass"}) else{return nil}
        guard checks.contains(where:{$0.service=="Local worker" && $0.passed}),
              checks.contains(where:{$0.service=="Local Oracle" && $0.passed}) else{return nil}
        return .init(title:"Local JB Worker Ready",state:"Pass",detail:"Last check: compatible worker greeting and Oracle TCP reachability verified. Save processing and Oracle operations still need testing.")
    }
    private func invalidatePortChecks(){
        checks=[];detailedChecks=[];checkedAt=nil;testedIP=""
    }
    var body:some View {
        List {
            Group {
            if !volunteerSetup {
            Section("Local helper setup") {
                DisclosureGroup("Garlic Worker vs. Garlic Local Worker") {
                    Text("Garlic Worker (garlic-worker-ps5.elf) connects to the GarlicSaves server. It does not provide the local worker protocol used by this app.").garlicFont(.subheadline)
                    Text("Garlic Local Worker (garlic-local-worker.elf) is the separate upstream GarlicTransfer helper bundled with this app. It provides the local Oracle (9022), worker (9023) and shutdown control (9024). You do not need to load the GarlicSaves server worker for local processing.").garlicFont(.subheadline)
                    Link(destination:URL(string:"https://github.com/earthonion/GarlicTransfer/tree/dad7aa1d01efaa408ffa85910e44985a1c5a0b11/poc/local_worker")!){Label("Bundled local helper — upstream source",systemImage:"arrow.up.right.square")}
                }
                Text("1. On your own jailbroken PS5, start a compatible ELF loader.").garlicFont(.subheadline)
                Text("2. Locate the PS5, or enter its IP and firmware and choose Connect directly by IP.").garlicFont(.subheadline)
                Text("3. Keep automatic deployment enabled, then choose Start local helper. The app sends its bundled helper only if the worker port refuses the connection.").garlicFont(.subheadline)
                Text("4. Rerun JB diagnostics. A compatible response on 9023 verifies the worker protocol.").garlicFont(.subheadline)
                Text("Diagnostics alone never start a helper. Firmware eligibility is not proof that the helper supports your jailbreak.").garlicFont(.caption).foregroundStyle(.secondary)
            }
            } else {
                Section("Worker setup") {
                    Text("Select your jailbroken PS5. Start the official worker from Contribute as a Worker after setup.").garlicFont(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Advanced firmware settings") {
                DisclosureGroup("Maximum JB firmware") {
                TextField("13.60",text:$draft).keyboardType(.decimalPad).disabled(blocked)
                Button("Save firmware limit") {
                    guard let value=JBFirmware.limit(draft) else{message="Enter a version such as 13.60.";return}
                    limit=value.description;draft=limit;message="Firmware limit saved."
                    if !JBFirmware.eligible(savedFirmware,limit:limit){clearSelection()}
                }.disabled(blocked || JBFirmware.limit(draft)==nil || draft==limit)
                Button("Restore default firmware limit"){limit=JBFirmware.defaultLimit;draft=limit;message="Default firmware limit restored.";if !JBFirmware.eligible(savedFirmware,limit:limit){clearSelection()}}.disabled(blocked)
                Text("This is a console eligibility filter, not a guarantee of jailbreak support.").garlicFont(.caption).foregroundStyle(.secondary)
                }
            }
            Section("JB PS5") {
                if let reason=model.localWorkerConfigurationBlockReason {
                    Label("Configuration protected",systemImage:"lock.circle").foregroundStyle(Color.orange)
                    Text(model.localized(reason)).garlicFont(.caption).foregroundStyle(.secondary)
                }
                if !savedIP.isEmpty {
                    LabeledContent("Selected console",value:(privacyMode ? model.localized("Hidden in Privacy mode") : savedIP))
                    LabeledContent("Firmware",value:(JBFirmware(savedFirmware)?.description ?? "Unknown")+(savedManual ? (savedReportedFirmware==JBFirmware(savedFirmware)?.description ? " — Worker reported" : " — User confirmed") : " — Sony reported"))
                    LabeledContent("Connection",value:savedManual ? "Direct IP" : "Sony discovery")
                    Button("Clear selection",role:.destructive){clearSelection();message=""}.disabled(blocked)
                }
                PrivacyTextField("PS5 IPv4 address (optional)",text:$manualIP).keyboardType(.numbersAndPunctuation).textInputAutocapitalization(.never).autocorrectionDisabled().disabled(inspectionBlocked)
                Button(locating ? "Locating JB PS5…" : "Locate JB PS5"){scan()}.disabled(inspectionBlocked)
                if locating {
                    if volunteerSetup {ProgressView("Locating PS5…")}
                    else {ProgressView("Checking Sony discovery and compatible workers")}
                    Text("Only private local addresses are checked. No payloads are sent.").garlicFont(.caption).foregroundStyle(.secondary)
                }
                TextField("PS5 firmware (e.g. 5.50)",text:$manualFirmware).keyboardType(.decimalPad).disabled(inspectionBlocked)
                Text("Firmware is detected when available. Enter it manually only if detection fails. The maximum is not the console firmware.").garlicFont(.caption).foregroundStyle(.secondary)
                Button("Connect directly by IP"){confirmDirect=true}.disabled(blocked || manualIP.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || !JBFirmware.eligible(manualFirmware,limit:limit))
                Text("Direct IP does not require Sony discovery. Confirm your console firmware yourself. A reachable listener alone does not verify jailbreak support.").garlicFont(.caption).foregroundStyle(.secondary)
                ForEach(results){console in
                    Button {
                        savedReportedFirmware="";savedManual=false;savedIP=console.ip;savedHostID=console.info.hostID;savedFirmware=console.info.firmware;manualIP=console.ip;manualFirmware=JBFirmware(console.info.firmware)?.description ?? "";checks=[];detailedChecks=[];testedIP="";checkedAt=nil;message=volunteerSetup ? "PS5 detected. Checking connection…" : "PS5 selected. Test the worker to verify compatibility."
                        if volunteerSetup {runChecks(ip:console.ip,firmware:nil)}
                    } label:{
                        HStack {
                            VStack(alignment:.leading){
                                Text(ConsoleInfo.privacyDisplayName(console.info.name,enabled:privacyMode))
                                Text((privacyMode ? "Hidden" : console.ip)+" · "+(JBFirmware(console.info.firmware)?.description ?? "Unknown")).font(.caption).foregroundStyle(.secondary)
                                if !volunteerSetup {
                                    Text(workerAddresses.contains(console.ip) ? "Sony discovery + compatible worker" : "Sony discovery · worker not verified").garlicFont(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if savedIP==console.ip && savedHostID==console.info.hostID {Image(systemName:"checkmark")}
                        }
                    }.disabled(blocked || !JBFirmware.eligible(console.info.firmware,limit:limit))
                }
                ForEach(workerAddresses.filter{ip in !results.contains(where:{$0.ip==ip})},id:\.self){ip in
                    Button {
                        if manualIP.trimmingCharacters(in:.whitespacesAndNewlines) != ip {
                            manualFirmware=ip==savedIP ? (JBFirmware(savedFirmware)?.description ?? "") : ""
                        }
                        manualIP=ip
                        if let detected=detectedFirmwares[ip] {manualFirmware=detected}
                        if JBFirmware.eligible(manualFirmware,limit:limit){confirmDirect=true}
                        else{message="Compatible worker found. Enter its firmware, then connect directly."}
                    }label:{
                        HStack {
                            VStack(alignment:.leading){
                                Label("Compatible PS5 worker",systemImage:"checkmark.circle")
                                Text(workerFirmwareLabel(for:ip)).garlicFont(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if confirmedFirmware(for:ip) != nil{Image(systemName:"checkmark")}
                        }
                    }.disabled(blocked)
                }
                if !volunteerSetup,!running,let ready=readyCheck {DiagnosticCheckRow(check:ready)}
                ForEach(discoveryRows.filter{!volunteerSetup || $0.title != "Compatible worker discovery"}){check in DiagnosticCheckRow(check:check)}
                if volunteerSetup {
                    Text("Select your PS5 or enter its IP manually if discovery fails.").garlicFont(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Automatic discovery checks Sony and the compatible worker independently. A worker-only result needs your confirmed firmware. If only the ELF listener is running, enter the IP manually.").garlicFont(.caption).foregroundStyle(.secondary)
                }
                Text("This selection is independent of your regular transfer PS5.").garlicFont(.caption).foregroundStyle(.secondary)
                if volunteerSetup {
                    if running && !locating {ProgressView()}
                    if !message.isEmpty {
                        if message == "PS5 detected. Ready for volunteer worker setup." {
                            Label("PS5 detected. Ready for volunteer worker setup.",systemImage:"checkmark.circle.fill").foregroundStyle(.green)
                        } else {Text(model.localized(privacyMode ? "Hidden in Privacy mode" : message)).garlicFont(.caption).foregroundStyle(.secondary)}
                    }
                    Button("Check volunteer worker readiness"){test()}.disabled(inspectionBlocked || (savedIP.isEmpty && manualIP.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty))
                    ForEach(detailedChecks.filter{!["Bundled helper","Auto-deploy"].contains($0.title)}){check in DiagnosticCheckRow(check:check)}
                    ForEach(checks){check in
                        DiagnosticCheckRow(check:.init(title:model.localized(check.service)+" · TCP "+String(check.port),state:check.passed ? "Pass" : "Warning",detail:model.localized(check.detail)))
                    }
                }
            }
            if !volunteerSetup {
            Section("Local worker controls") {
                Button("Start local helper"){confirmStart=true}.disabled(running || !model.canStartLocalHelper || model.localConfig==nil)
                Button("Stop local helper",role:.destructive){invalidatePortChecks();model.stopLocalHelper()}.disabled(blocked || model.localConfig==nil)
                Text(model.localized(privacyMode ? "Hidden in Privacy mode" : model.status)).garlicFont(.caption).foregroundStyle(.secondary)
                Text("The PS5 must already be jailbroken with a compatible ELF listener. Local save processing is experimental. Only helpers started by the app are stopped automatically.").garlicFont(.caption).foregroundStyle(.secondary)
            }
            Section("Local worker diagnostics") {
                Text("Read-only port checks. Running diagnostics does not deploy the helper, even with automatic deployment enabled.").garlicFont(.caption).foregroundStyle(.secondary)
                if let checkedAt {LabeledContent("Last checked",value:checkedAt.formatted(date:.omitted,time:.standard))}
                Button("Run all JB diagnostics"){test()}.disabled(inspectionBlocked || (savedIP.isEmpty && manualIP.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty))
                if !running,let ready=readyCheck {DiagnosticCheckRow(check:ready)}
                if listenerOnly {
                    Label("Payload listener reachable — local worker not verified",systemImage:"exclamationmark.triangle").foregroundStyle(Color.orange)
                    Text("The ELF listener accepts TCP connections, but the expected local worker has not responded. The GarlicSaves server worker is not a substitute for the bundled local helper.").garlicFont(.subheadline)
                    if !startupMatchesSelection {
                        Text("Confirm this console's IP and firmware using Connect directly by IP, then run diagnostics again.").garlicFont(.caption).foregroundStyle(.secondary)
                    }else if !autoDeploy {
                        Text("Enable automatic deployment under Local worker controls or start the correct local helper manually.").garlicFont(.caption).foregroundStyle(.secondary)
                    }else{
                        Button{confirmStart=true}label:{Label("Start local helper",systemImage:"play.circle.fill")}
                            .disabled(running || !model.canStartLocalHelper)
                    }
                    Text("After startup completes, run diagnostics again. A successful connection to the loader does not prove that the helper started.").garlicFont(.caption).foregroundStyle(.secondary)
                }
                if let startup=TesterDiagnosticsStore.shared.groups["Local helper startup"] {
                    ForEach(startup){check in DiagnosticCheckRow(check:check)}
                }
                ForEach(detailedChecks){check in DiagnosticCheckRow(check:check)}
                if checks.isEmpty {
                    Text("TCP \(String(loaderPort)) · Payload listener")
                    Text("TCP 9022 · Local Oracle")
                    Text("TCP 9023 · Local worker")
                    Text("TCP 9024 · Helper shutdown")
                }
                ForEach(checks){check in
                    VStack(alignment:.leading,spacing:4){
                        Label("\(check.service) · TCP \(String(check.port))",systemImage:check.passed ? "checkmark.circle" : "xmark.circle").foregroundStyle(check.passed ? Color.green : Color.orange)
                        Text(model.localized(privacyMode ? (check.passed ? "Reachable" : "Not verified") : check.detail)).garlicFont(.caption).foregroundStyle(.secondary)
                    }
                }
                if !discoveryRows.isEmpty || !checks.isEmpty || !detailedChecks.isEmpty {
                    if !checks.isEmpty || !detailedChecks.isEmpty {Text(TesterDiagnosticsStore.jbAdvice(checks:checks,rows:detailedChecks)).garlicFont(.subheadline).foregroundStyle(.secondary)}
                    ShareLink(item:diagnosticReport){Label("Share worker diagnostics",systemImage:"square.and.arrow.up")}
                    Button("Copy diagnostic report"){UIPasteboard.general.string=diagnosticReport}
                }
                if running {ProgressView()}
                if !message.isEmpty {Text(model.localized(privacyMode ? "Hidden in Privacy mode" : message)).garlicFont(.caption).foregroundStyle(.secondary)}
                Button("Open iOS app settings"){if let url=URL(string:UIApplication.openSettingsURLString){openURL(url)}}
                Text("A successful response confirms network access; missing replies do not prove permission was denied. Oracle and shutdown TCP checks do not execute operations.").garlicFont(.caption).foregroundStyle(.secondary)
            }
            Section("Advanced worker settings") {
                DisclosureGroup("Local worker controls") {
                if LocalJBSession.experimentalAvailable {
                    Toggle("Experimental helper v1.7.5",isOn:$experimentalHelper).disabled(blocked)
                    if model.useLocalWorker {
                        Toggle("Experimental original CoW reuse",isOn:$reuseOriginalCow).disabled(blocked || !experimentalHelper)
                        Text("For local encryption tests only. Requires the linked original and matching workspace. Existing game files may grow or shrink within available capacity. Adding or removing files and changing system files are not supported. Keep backups.").garlicFont(.caption).foregroundStyle(.secondary)
                    }
                    Text("Off keeps the proven helper. Changing this option does not replace an already running worker. Stop the current helper, then start it again to deploy the selected version.").garlicFont(.caption).foregroundStyle(.secondary)
                }

                Toggle("Automatically deploy helper",isOn:$autoDeploy).disabled(blocked)
                Stepper("Payload port: \(String(loaderPort))",value:$loaderPort,in:1...65535).disabled(blocked)
                Toggle("Stop app-started helper after work",isOn:$autoStop).disabled(blocked)
                }
            }
            Section("Local JB testing") {
                NavigationLink {TesterDiagnosticsView(model:model,localJB:true)} label:{
                    Label("Local JB Tester Diagnostics",systemImage:"stethoscope")
                }
                Text("Run the connection diagnostics above first. Then test a disposable save.").garlicFont(.caption).foregroundStyle(.secondary)
            }
            } else {
                Section("Worker configuration") {
                    LabeledContent("Payload listener",value:"9021")
                    if loaderPort != 9021 {
                        Button("Use official payload port"){loaderPort=9021}.disabled(blocked)
                    }
                }
            }
            }.listRowBackground(palette.card)
        }.garlicListBackground(palette.background).navigationTitle(model.localized(volunteerSetup ? "Configure JB PS5" : "Personal Jailbreak Helper - Experimental")).onAppear{
            model.beginJBConfiguration(discoveryScope)
            draft=limit;manualIP=savedIP;manualFirmware=JBFirmware(savedFirmware)?.description ?? ""
        }
        .onDisappear{model.endJBConfiguration(discoveryScope)}
        .confirmationDialog("Confirm direct PS5 connection",isPresented:$confirmDirect,titleVisibility:.visible){
            Button("Connect to my jailbroken PS5"){direct()}
            Button("Cancel",role:.cancel){}
        } message:{Text("Use only your own jailbroken PS5. The IP and firmware are user supplied, not verified by Sony discovery. No payload is sent during this check.")}
        .confirmationDialog("Start the bundled local helper?",isPresented:$confirmStart,titleVisibility:.visible){
            Button("Start local helper"){invalidatePortChecks();model.startLocalHelper()}
            Button("Cancel",role:.cancel){}
        }message:{Text("Confirm the selected IP belongs to your own jailbroken PS5. If the compatible worker is not listening and automatic deployment is enabled, the app sends its bundled local helper to the configured ELF listener. No save data is sent.")}
        .onChange(of:savedIP){_,_ in model.localConfigurationChanged()}
        .onChange(of:savedHostID){_,_ in model.localConfigurationChanged()}
        .onChange(of:savedFirmware){_,_ in model.localConfigurationChanged()}
        .onChange(of:limit){_,_ in invalidatePortChecks();model.localConfigurationChanged()}
        .onChange(of:savedManual){_,_ in model.localConfigurationChanged()}
        .onChange(of:loaderPort){_,_ in invalidatePortChecks();model.localConfigurationChanged()}
        .onChange(of:experimentalHelper){_,_ in invalidatePortChecks();model.localConfigurationChanged()}
    }
    private func clearSelection(){savedReportedFirmware="";detectedFirmwares=[:];savedIP="";savedHostID="";savedFirmware="";savedManual=false;checks=[];detailedChecks=[];checkedAt=nil;testedIP="";workerAddresses=[];results=[];discoveryRows=[]}
    private func scan(){
        guard !inspectionBlocked else{return}
        let ip=manualIP.trimmingCharacters(in:.whitespacesAndNewlines)
        let cached=savedIP
        let started=Date()
        running=true;locating=true;results=[];workerAddresses=[];detectedFirmwares=[:];discoveryRows=[];checks=[];detailedChecks=[];checkedAt=nil;testedIP="";message=""
        TesterDiagnosticsStore.shared.add("Combined Sony and local worker discovery started")
        Task {
            defer{running=false;locating=false;checkedAt=Date()}
            let result=await Task.detached(priority:.userInitiated){ () -> ([LocatedConsole],[String],[DiagnosticCheck],[String:String]) in
                let manual=ip.isEmpty ? nil : ip
                let preferred=cached.isEmpty ? nil : cached
                var sony:[LocatedConsole]=[]
                var workers:[String]=[]
                var firmwares:[String:String]=[:]
                var rows:[DiagnosticCheck]=[]
                do{
                    sony=try LANDiscovery.scan(manualIP:manual,cachedIP:preferred,responseWindow:6)
                    rows.append(.init(title:"Sony discovery",state:sony.isEmpty ? "Warning" : "Pass",detail:"\(sony.count) response(s); worker discovery runs separately."))
                }catch{
                    rows.append(.init(title:"Sony discovery",state:"Warning",detail:PrivacyText.redact(error.localizedDescription)))
                }
                TesterDiagnosticsStore.emit("Sony discovery finished with \(sony.count) response(s); checking compatible workers")
                do{
                    let result=try LocalJBSession.discoverWorkers(manualIP:manual,cachedIP:preferred,sonyIPs:sony.map(\.ip))
                    workers=result.addresses;firmwares=result.firmwares
                    rows.append(.init(title:"Compatible worker discovery",state:workers.isEmpty ? "Warning" : "Pass",detail:"\(workers.count) valid worker greeting(s) across \(result.attempted) local address(es)."))
                }catch{
                    rows.append(.init(title:"Compatible worker discovery",state:"Fail",detail:PrivacyText.redact(error.localizedDescription)))
                }
                if !workers.isEmpty {
                    rows=rows.map{row in
                        guard row.title=="Sony discovery",row.state=="Warning" else{return row}
                        return .init(title:row.title,state:"Info",detail:"No usable Sony reply; compatible worker discovery succeeded. Sony discovery is optional for a confirmed direct-IP connection.")
                    }
                }
                return (sony,workers,rows,firmwares)
            }.value
            results=result.0;workerAddresses=result.1;discoveryRows=result.2;detectedFirmwares=result.3
            if !ip.isEmpty {
                if let detected=detectedFirmwares[ip] {manualFirmware=detected}
                else if let console=results.first(where:{$0.ip==ip}),let firmware=JBFirmware(console.info.firmware) {manualFirmware=firmware.description}
            }
            TesterDiagnosticsStore.shared.capture("Local JB discovery",rows:discoveryRows,started:started)
            if volunteerSetup && results.contains(where:{JBFirmware.eligible($0.info.firmware,limit:limit)}) {
                message="PS5 detected. Select your console to continue."
            }else if !workerAddresses.isEmpty {
                message="Compatible worker found. Choose your console and confirm firmware if required."
            }else if results.contains(where:{JBFirmware.eligible($0.info.firmware,limit:limit)}) {
                message="Sony discovery found an eligible console. Select it, then test the worker."
            }else if !results.isEmpty {
                message="No Sony-discovered console is within the firmware limit."
            }else{
                message="No Sony reply or compatible worker found. If the ELF listener is running, enter the PS5 IP and firmware and use Connect directly by IP."
            }
        }
    }
    private var diagnosticReport:String {
        let header=["GarlicTransfer local JB diagnostics","Build: "+AppBuild.display,"iOS "+UIDevice.current.systemVersion,
                    "Checked: "+(checkedAt?.formatted(date:.abbreviated,time:.standard) ?? "Not run"),
                    "No payload sent during these port checks. TCP reachability is not proof of jailbreak support."]
        let startup=(TesterDiagnosticsStore.shared.groups["Local helper startup"] ?? []).map{"\($0.title): \($0.state) — "+$0.detail}
        let readiness=readyCheck.map{["\($0.title): \($0.state) — "+$0.detail]} ?? []
        let advice=checks.isEmpty ? [] : ["Next step: "+TesterDiagnosticsStore.jbAdvice(checks:checks,rows:detailedChecks)]
        return (header + readiness + startup + advice + discoveryRows.map{"\($0.title): \($0.state) — "+$0.detail} + detailedChecks.map{"\($0.title): \($0.state) — "+$0.detail} +
          checks.map{"\($0.service) TCP \($0.port): \($0.passed ? "PASS" : "NOT VERIFIED") — "+(privacyMode ? ($0.passed ? "Reachable" : "Not verified") : $0.detail)}).joined(separator:"\n")
    }
    private func direct(){
        guard !blocked else{message=model.localWorkerConfigurationBlockReason ?? "Configuration is unavailable.";return}
        let ip=manualIP.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let firmware=JBFirmware(manualFirmware),JBFirmware.eligible(firmware.description,limit:limit) else {message="Enter eligible PS5 firmware.";return}
        runChecks(ip:ip,firmware:firmware.description)
    }
    private func test(){
        let entered=manualIP.trimmingCharacters(in:.whitespacesAndNewlines)
        runChecks(ip:entered.isEmpty ? savedIP : entered,firmware:nil)
    }
    private func runChecks(ip:String,firmware:String?){
        guard !inspectionBlocked else{return}
        guard let port=UInt16(exactly:loaderPort),port>0 else{message="Invalid payload port.";return}
        let deploy=autoDeploy
        let contribution=volunteerSetup
        let experimental=experimentalHelper && LocalJBSession.experimentalAvailable
        let enteredFirmware=firmware ?? (manualFirmware.isEmpty ? savedFirmware : manualFirmware)
        let maximum=limit
        let selectedHost=savedHostID
        let selectedIP=savedIP
        let started=Date()
        TesterDiagnosticsStore.shared.add("JB checks started; Sony discovery window up to 6 seconds")
        running=true;checks=[];detailedChecks=[];testedIP="";message=""
        Task {
            defer{running=false;checkedAt=Date()}
            let result=await Task.detached(priority:.userInitiated){ () -> ([DiagnosticCheck],[LocalJBPortResult]) in
                var rows:[DiagnosticCheck]=[]
                let helper=LocalJBSession.bundledHelperStatus(experimental:experimental)
                rows.append(.init(title:"Bundled helper",state:helper.0 ? "Pass" : "Fail",detail:helper.1))
                rows.append(.init(title:"Auto-deploy",state:"Info",detail:deploy ? "Enabled" : "Disabled"))
                let entered=JBFirmware(enteredFirmware)
                rows.append(.init(title:"Entered firmware eligibility",state:entered == nil ? "Not tested" : (JBFirmware.eligible(enteredFirmware,limit:maximum) ? "Pass" : "Fail"),detail:(entered?.description ?? "Not provided")+" / maximum "+maximum+" (user input; not proof of JB support)"))
                do {
                    let (local,mask)=try LANDiscovery.wifi()
                    rows.append(.init(title:"Private IPv4 Wi-Fi",state:"Pass",detail:"Supported local Wi-Fi interface available."))
                    guard let peer=IPv4DiscoveryScope.parse(ip),IPv4DiscoveryScope.allowed(peer,local:local,mask:mask) else{
                        rows.append(.init(title:"PS5 address / subnet",state:"Fail",detail:"Enter a different private IPv4 address on the same subnet."))
                        return (rows,[])
                    }
                    rows.append(.init(title:"PS5 address / subnet",state:"Pass",detail:"Address is on the supported local subnet; reachability not yet verified."))
                }catch{
                    rows.append(.init(title:"Private IPv4 Wi-Fi",state:"Fail",detail:"No supported private Wi-Fi interface."))
                    return (rows,[])
                }
                var sonyReply=false
                do{
                    let found=try LANDiscovery.scan(manualIP:ip,cachedIP:nil,responseWindow:6)
                    if let console=found.first{
                        sonyReply=true
                        rows.append(.init(title:"Sony UDP discovery",state:"Pass",detail:"PS5 response received."))
                        rows.append(.init(title:"Reported firmware",state:JBFirmware.eligible(console.info.firmware,limit:maximum) ? "Pass" : "Fail",detail:(JBFirmware(console.info.firmware)?.description ?? "Unrecognized")+" / maximum "+maximum))
                        if ip==selectedIP && !selectedHost.isEmpty {
                            let match=console.info.hostID.caseInsensitiveCompare(selectedHost) == .orderedSame
                            rows.append(.init(title:"Saved console identity",state:match ? "Pass" : "Fail",detail:match ? "Matches saved console" : "Console identity changed; select it again."))
                        }
                    }else{rows.append(.init(title:"Sony UDP discovery",state:"Warning",detail:"No response; direct IP can still work."))}
                }catch{rows.append(.init(title:"Sony UDP discovery",state:"Warning",detail:"Discovery failed; check Local Network permission."))}
                let ports=(try? (contribution ? LocalJBSession.volunteerDiagnostics(ip:ip,loaderPort:port) : LocalJBSession.diagnostics(ip:ip,loaderPort:port))) ?? []
                if ports.contains(where:{$0.service=="Local worker" && $0.passed}) {
                    rows=rows.map{row in
                        guard row.title=="Sony UDP discovery",row.state=="Warning" else{return row}
                        return .init(title:row.title,state:"Info",detail:"No usable Sony reply; compatible local worker responded. Sony discovery is optional in direct-IP mode.")
                    }
                }
                if let detected=ports.first(where:{$0.service=="Local worker" && $0.passed})?.firmware {
                    rows.append(.init(title:"Worker-reported firmware",state:JBFirmware.eligible(detected,limit:maximum) ? "Pass" : "Fail",detail:detected+" / maximum "+maximum))
                }
                let network=sonyReply || ports.contains{ $0.passed && (!contribution || $0.service=="Payload listener") }
                rows.append(.init(title:"Local Network access / reachability",state:network ? "Pass" : "Warning",detail:network ? "At least one PS5 service responded." : "No verified response. Check iOS Local Network permission, IP, PS5 state and router isolation. Permission itself cannot be read directly."))
                if ports.isEmpty{rows.append(.init(title:"Worker port checks",state:"Not tested",detail:"Network prerequisites changed or connection checks could not start."))}
                return (rows,ports)
            }.value
            detailedChecks=result.0;checks=result.1;testedIP=ip
            do {
                let worker=checks.contains{$0.service=="Local worker" && $0.passed}
                let listener=checks.contains{$0.service=="Payload listener" && $0.passed}
                let detected=checks.first(where:{$0.service=="Local worker" && $0.passed})?.firmware
                if let detected {detectedFirmwares[ip]=detected;manualFirmware=detected}
                let chosen=detected ?? firmware
                if let chosen,model.canConfigureLocalWorker,JBFirmware.eligible(chosen,limit:limit),
                   !detailedChecks.contains(where:{$0.state=="Fail" && ["Reported firmware","Worker-reported firmware","Saved console identity"].contains($0.title)}),
                   (firmware != nil || ip==savedIP && savedManual),worker || ((deploy || contribution) && listener){
                    savedIP=ip;savedHostID="";savedFirmware=chosen;savedManual=true
                    savedReportedFirmware=detected ?? ""
                }
                if contribution && worker {message="Stop the personal local helper before contributing."}
                else if contribution {
                    if listener && port==9021 && savedIP==ip && JBFirmware.eligible(savedFirmware,limit:limit) && !detailedChecks.contains(where:{$0.state=="Fail" && $0.title != "Bundled helper"}) && checks.count==5 && checks.allSatisfy(\.passed) && !model.volunteerMayBeRunning {
                        message="PS5 detected. Ready for volunteer worker setup."
                    } else if model.volunteerMayBeRunning {message="Check the recorded volunteer session before starting another worker."}
                    else if !listener {message="Start the payload loader on your PS5 and check the connection again."}
                    else if checks.contains(where:{!$0.passed}) {message="Volunteer readiness blocked. Review the port checks below."}
                    else {message="Check the selected PS5, firmware and payload port before continuing."}
                }
                else if firmware != nil && (worker || listener) && !model.canConfigureLocalWorker {
                    message=model.localWorkerConfigurationBlockReason ?? "Configuration is unavailable."
                }
                else if worker {message="Compatible helper detected."}
                else if listener {message=deploy ? "Payload listener reachable. Start local helper to verify compatibility." : "Payload listener reachable. Enable automatic deployment or start the compatible helper manually."}
                else {message="No compatible worker or payload listener detected. Check the IP, local network access and PS5 listener."}
            }
            var rows=detailedChecks + checks.map{DiagnosticCheck(title:"\($0.service) TCP \($0.port)",state:$0.passed ? "Pass" : "Warning",detail:$0.detail)}
            if let ready=readyCheck {rows.insert(ready,at:0)}
            TesterDiagnosticsStore.shared.capture(contribution ? "Volunteer worker" : "Local JB",rows:rows,started:started)
        }
    }
}
