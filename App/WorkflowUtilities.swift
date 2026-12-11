import SwiftUI
import UIKit
import Foundation
import GarlicCore
import CoreTransferable
import UniformTypeIdentifiers

/// Share diagnostics as a real, protected UTF-8 text attachment rather than
/// a String that messaging apps may paste into a character-limited composer.
struct DiagnosticTextExport:Transferable {
    let text:String
    let filename:String
    static var transferRepresentation:some TransferRepresentation {
        FileRepresentation(exportedContentType:.plainText) { item in
            SentTransferredFile(try item.makeFile())
        }
    }
    // Materialize the attachment before showing UIKit's share sheet. Some
    // share extensions expect a file URL rather than a deferred Transferable.
    func makeFile()throws->URL {
            let fm=FileManager.default
            let root=fm.temporaryDirectory.appendingPathComponent("GarlicTransfer-DiagnosticShare",isDirectory:true)
            try fm.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.complete])
            // Limit retention of temporary copies without touching active shares.
            let cutoff=Date().addingTimeInterval(-24*60*60)
            if let folders=try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey,.contentModificationDateKey],options:[.skipsHiddenFiles]) {
                for folder in folders {
                    guard UUID(uuidString:folder.lastPathComponent) != nil,
                          let v=try? folder.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey,.contentModificationDateKey]),
                          v.isDirectory==true,v.isSymbolicLink != true,
                          let date=v.contentModificationDate,date<cutoff else{continue}
                    try? fm.removeItem(at:folder)
                }
            }
            let folder=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
            try fm.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.protectionKey:FileProtectionType.complete])
            let url=folder.appendingPathComponent(filename)
            do {try Data(text.utf8).write(to:url,options:[.atomic,.completeFileProtection])}
            catch {try? fm.removeItem(at:folder);throw error}
            return url
    }
}

private struct ActivityLogShareRequest:Identifiable {
    let id=UUID()
    let file:URL
}

private struct ActivityLogShareSheet:UIViewControllerRepresentable {
    let file:URL
    func makeUIViewController(context:Context)->UIActivityViewController {
        // Pass only the materialized file URL, never a plain-text item or
        // web URL. Retain the protected file for deferred extension reads.
        UIActivityViewController(activityItems:[file],applicationActivities:nil)
    }
    func updateUIViewController(_ controller:UIActivityViewController,context:Context){}
}

enum AppearanceMode:String,CaseIterable {
    case system="Default",light="Light",dark="Dark"
    var preferredScheme:ColorScheme? {
        switch self {
        case .system:return nil
        case .light:return .light
        case .dark:return .dark
        }
    }
}
enum MobileTheme:String,CaseIterable {
    case classic="Garlic Classic",spicy="Spicy Garlic",chill="Chill Onion",evil="Evil Onion",green="Green Onion",onion="Onion",neon="Neon Green"
    var scheme:ColorScheme { self == .onion ? .light : .dark }
    private var palette:(UInt32,UInt32,UInt32) {
        switch self {
        case .classic:return (0x0b0f14,0x161d27,0x4a90d9)
        case .spicy:return (0x0a1117,0x16242e,0xad5260)
        case .chill:return (0x101316,0x1b2328,0x64d2e0)
        case .evil:return (0x17101e,0x281b34,0xc28aff)
        case .green:return (0x101811,0x18291d,0x8ade72)
        case .onion:return (0xfafafa,0xf0f3f7,0x246ca8)
        case .neon:return (0x000000,0x101410,0x39ff14)
        }
    }
    private func color(_ hex:UInt32)->Color {Color(red:Double((hex>>16)&255)/255,green:Double((hex>>8)&255)/255,blue:Double(hex&255)/255)}
    var background:Color {color(palette.0)}
    var surface:Color {color(palette.1)}
    var accent:Color {color(palette.2)}
    // Keep the original palette in its native appearance, but use
    // contrast-appropriate surfaces when the user overrides light/dark.
    func background(for scheme:ColorScheme)->Color {
        if scheme==self.scheme {return background}
        return scheme == .light ? Color(uiColor:.systemGroupedBackground) : color(0x0b0f14)
    }
    func surface(for scheme:ColorScheme)->Color {
        if scheme==self.scheme {return surface}
        return scheme == .light ? Color(uiColor:.secondarySystemGroupedBackground) : color(0x161d27)
    }
}
struct ReportLine: Codable, Identifiable {
    var id=UUID()
    let date:Date
    let category:String
    let message:String
    var hostedJobFingerprint:String?=nil
    private var diagnosticPrefix:String {DiagnosticCatalog.prefix(for:message)}
    var text:String {"\(date.ISO8601Format()) [\(category)] \(diagnosticPrefix)\(message)"}
    func localizedText(language:String)->String {
        let category=AppLocalization.translatedMessage(self.category,language:language)
        let message=AppLocalization.translatedMessage(self.message,language:language)
        return "\(date.ISO8601Format()) [\(category)] \(diagnosticPrefix)\(message)"
    }
    static func redact(_ input:String)->String {
        var value=String(input.prefix(1000))
        for pattern in [
            #"(?i)\b(?:[a-f0-9]{16,}|[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})\b"#,
            #"\b(?:[0-9]{1,3}\.){3}[0-9]{1,3}\b"#,
            #"(?i)(?:worker[_ -]?key|job[_ -]?token|authorization|bearer)\s*[:=]\s*\S+"#,
            #"(?i)(?:/private/var/|/var/mobile/)[^\s]+"#
        ] {value=value.replacingOccurrences(of:pattern,with:"[redacted]",options:.regularExpression)}
        return value
    }
}
@MainActor private struct ActivityLogTextDocument:FileDocument {
    static var readableContentTypes:[UTType]{[.plainText]}
    var text:String
    init(text:String){self.text=text}
    init(configuration:ReadConfiguration)throws {
        guard let data=configuration.file.regularFileContents else{throw CocoaError(.fileReadCorruptFile)}
        text=String(decoding:data,as:UTF8.self)
    }
    func fileWrapper(configuration:WriteConfiguration)throws->FileWrapper {
        FileWrapper(regularFileWithContents:Data(text.utf8))
    }
}

struct ReportLogView:View {
    @AppStorage("privacyMode") private var privacyMode=false
    @ObservedObject var model:Model
    var uploadsOnly=false
    @State private var confirmClear=false
    @State private var exporting=false
    @State private var document=ActivityLogTextDocument(text:"")
    @State private var shareRequest:ActivityLogShareRequest?
    @State private var showExportNotice=false
    @State private var exportNotice=""
    private var entries:[ReportLine] {uploadsOnly ? model.uploadHistory : model.logs}
    private var exportText:String {model.privateReport(uploadsOnly ? model.uploadHistoryReport : model.reportText,enabled:true)}
    private var exportFilename:String {uploadsOnly ? "GarlicTransfer-upload-history" : "GarlicTransfer-activity-log"}
    private func notify(_ message:String) {
        exportNotice=message
        showExportNotice=true
    }
    private func copyLogs() {
        UIPasteboard.general.setItems([[UTType.plainText.identifier:exportText]],options:[.localOnly:true])
        notify("Logs copied.")
    }
    private func shareLogsFile() {
        do {
            let file=try DiagnosticTextExport(text:exportText,filename:exportFilename+".txt").makeFile()
            shareRequest=ActivityLogShareRequest(file:file)
        } catch {
            notify("Export failed")
        }
    }
    var body:some View {
        ScrollViewReader {proxy in
            ScrollView {
                LazyVStack(alignment:.leading,spacing:3) {
                    if entries.isEmpty {Text(model.localized(uploadsOnly ? "No cached upload logs." : "No log entries yet."))}
                    ForEach(entries) {line in
                        Text(AppLocalization.displayCopy(uploadsOnly ? model.privateReport(line.localizedText(language:model.uiLanguage),enabled:privacyMode) : model.activityDisplayText(line,privateMode:privacyMode)))
                            .font(.system(.caption2,design:.monospaced))
                            .lineSpacing(0)
                            .textSelection(.enabled)
                            .frame(maxWidth:.infinity,alignment:.leading)
                    }
                    Color.clear.frame(height:1).id("end")
                }.padding(.horizontal,12).padding(.vertical,6)
            }.onAppear{proxy.scrollTo("end",anchor:.bottom)}
            .onChange(of:entries.last?.id){_,_ in proxy.scrollTo("end",anchor:.bottom)}
        }
        .navigationTitle(model.localized(uploadsOnly ? "Upload History" : "Activity log"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement:.topBarTrailing) {
                Button(action:copyLogs) {Image(systemName:"doc.on.doc")}
                    .accessibilityLabel("Copy logs")
                Menu {
                    Button {
                        document=ActivityLogTextDocument(text:exportText)
                        exporting=true
                    } label: {
                        Label("Save to Files (.txt)",systemImage:"folder")
                    }
                    Button(action:shareLogsFile) {
                        Label("Export Logs",systemImage:"doc.text")
                    }
                    ShareLink(item:exportText) {
                        Label("Share as text",systemImage:"text.alignleft")
                    }
                } label: {Image(systemName:"square.and.arrow.up")}
                    .accessibilityLabel(Text(LocalizedStringKey(uploadsOnly ? "Share full upload log" : "Share activity log")))
                Button("Clear"){confirmClear=true}.disabled(uploadsOnly && !model.canClearCache)
            }
        }
        .safeAreaInset(edge:.bottom,spacing:0) {
            Text("Review before sharing. Redaction may miss personal details.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal,12)
                .padding(.vertical,6)
                .frame(maxWidth:.infinity,alignment:.leading)
                .background(.regularMaterial)
        }
        .sheet(item:$shareRequest) { request in
            ActivityLogShareSheet(file:request.file)
        }
        .fileExporter(isPresented:$exporting,document:document,contentType:.plainText,defaultFilename:exportFilename) {result in
            document=ActivityLogTextDocument(text:"")
            switch result {
            case .success:notify("Logs exported.")
            case .failure:notify("Export failed")
            }
        }
        .alert(Text(LocalizedStringKey(exportNotice)),isPresented:$showExportNotice) {
            Button("OK",role:.cancel){}
        }
        .confirmationDialog("Clear diagnostic history?",isPresented:$confirmClear) {
            Button("Clear log",role:.destructive){if uploadsOnly {model.clearUploadHistory()} else {model.clearLogs()}}
        }
    }
}

@MainActor struct BugReportView:View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @ObservedObject var model:Model
    @State private var metadata:String
    @State private var logSnapshot:String
    @State private var description=""
    @FocusState private var descriptionFocused:Bool
    @State private var includeLogs=true
    @State private var reviewed=false
    @State private var exporting=false
    @State private var continueAfterExport=false
    @State private var document=ActivityLogTextDocument(text:"")
    @State private var notice=""
    @State private var showNotice=false

    init(model:Model) {
        self.model=model
        _metadata=State(initialValue:FeedbackReport.bugMetadata(
            backend:model.useLocalWorker ? "Local JB Worker (Experimental)" : "GarlicSaves",
            transferBackend:model.useLocalTransferOracle ? "Local JB Worker (Experimental)" : "GarlicSaves",
            proxyEnabled:!model.proxyAddress.isEmpty))
        _logSnapshot=State(initialValue:model.privateReport(model.reportText,enabled:true))
    }

    private var draft:BugReportDraft {
        BugReportDraft(metadata:metadata,
                       description:model.privateReport(description,enabled:true),
                       logs:includeLogs ? logSnapshot : nil)
    }
    private var canShare:Bool {!includeLogs || reviewed}

    private func notify(_ text:String) {notice=text;showNotice=true}
    private func copy(_ text:String) {
        UIPasteboard.general.setItems([[UTType.plainText.identifier:text]],options:[.localOnly:true])
    }
    private func continueToGitHub() {
        guard canShare,let handoff=draft.handoff() else{return}
        if handoff.copyRequired {copy(draft.clipboardBody)}
        openURL(handoff.url) {accepted in
            if !accepted {notify("Could not open GitHub.")}
        }
    }

    var body:some View {
        NavigationStack {
            Form {
                Section("Device Information") {
                    Text(verbatim:metadata)
                        .font(.system(.caption,design:.monospaced))
                        .textSelection(.enabled)
                }
                Section("Issue Description") {
                    TextField("Describe what happened (optional)",text:$description,axis:.vertical)
                        .lineLimit(4...12)
                        .focused($descriptionFocused)
                    Text("Review the report before sharing. Do not enter account IDs, tokens, console names or other private details.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Include recent activity log",isOn:$includeLogs)
                    if includeLogs {
                        NavigationLink {
                            ScrollView {
                                Text(verbatim:logSnapshot)
                                    .font(.system(.caption2,design:.monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth:.infinity,alignment:.leading)
                                    .padding()
                            }.navigationTitle("Activity log")
                        } label: {
                            Label("Preview logs",systemImage:"doc.text.magnifyingglass")
                        }
                        Text("GarlicTransfer-activity-log.txt")
                            .font(.caption).foregroundStyle(.secondary)
                        Toggle("I reviewed the logs for private information",isOn:$reviewed)
                        Text("Reviewed log text may appear in the GitHub URL and browser history.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button {
                            copy(logSnapshot)
                            notify("Logs copied.")
                        } label: {Label("Copy logs",systemImage:"doc.on.doc")}
                        .disabled(!reviewed)
                        Button {
                            continueAfterExport=false
                            document=ActivityLogTextDocument(text:logSnapshot)
                            exporting=true
                        } label: {Label("Save to Files (.txt)",systemImage:"folder")}
                        .disabled(!reviewed)
                    }
                } footer: {
                    Text("Review before sharing. Redaction may miss personal details.")
                }
                Section {
                    NavigationLink("Preview report") {
                        ScrollView {
                            Text(verbatim:draft.clipboardBody)
                                .font(.system(.caption,design:.monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth:.infinity,alignment:.leading)
                                .padding()
                        }.navigationTitle("Report preview")
                    }
                    Button {
                        copy(draft.clipboardBody)
                        notify("Report copied.")
                    } label: {Label("Copy bug report",systemImage:"doc.on.doc")}
                    .disabled(!canShare)
                    Button(action:continueToGitHub) {
                        Label("Continue to GitHub",systemImage:"arrow.up.right.square")
                    }.disabled(!canShare || draft.handoff()==nil)
                    if let handoff=draft.handoff() {
                        switch handoff.logInclusion {
                        case .full:
                            Text("Reviewed logs will be prefilled on GitHub.")
                                .font(.caption).foregroundStyle(.secondary)
                        case .excerpt,.attachmentOnly:
                            Text("Full logs are too large to prefill. Attach the saved .txt on GitHub or paste the copied report.")
                                .font(.caption).foregroundStyle(.secondary)
                            Button {
                                continueAfterExport=true
                                document=ActivityLogTextDocument(text:logSnapshot)
                                exporting=true
                            } label: {Label("Save log and continue to GitHub",systemImage:"folder")}
                            .disabled(!canShare)
                        case .none:
                            if handoff.copyRequired {
                                Text("Continuing copies the full report. Paste it into the GitHub issue body, replacing the prefilled text.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text("Nothing is submitted automatically. GitHub issues are public.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Bug Report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement:.keyboard) {
                    Spacer()
                    Button("Done"){descriptionFocused=false}
                }
                ToolbarItem(placement:.cancellationAction) {
                    Button("Cancel"){dismiss()}
                }
            }
            .onChange(of:includeLogs) {_,_ in reviewed=false}
            .fileExporter(isPresented:$exporting,document:document,contentType:.plainText,defaultFilename:"GarlicTransfer-activity-log") {result in
                document=ActivityLogTextDocument(text:"")
                let shouldContinue=continueAfterExport
                continueAfterExport=false
                switch result {
                case .success:
                    if shouldContinue {continueToGitHub()} else {notify("Logs exported.")}
                case .failure:notify("Export failed")
                }
            }
            .alert(Text(LocalizedStringKey(notice)),isPresented:$showNotice) {
                Button("OK",role:.cancel){}
            }
        }
    }
}

@MainActor struct ExperimentalView:View {
    @Environment(\.garlicScreenPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("privacyMode") private var privacyMode=false
    @AppStorage("experimentalDownloadLayout") private var experimentalDownloadLayout=false
    @AppStorage("experimentalLocalSaveEditor") private var experimentalLocalSaveEditor=false
    @ObservedObject var model:Model
    @ObservedObject var updates:UpdateMonitor
    private enum CacheAction: String, Identifiable {
        case clear, resetMetadata
        var id: String { rawValue }
    }
    @State private var cacheAction:CacheAction?
    @State private var pythonCheckRunning=false
    @State private var pythonCheckResult:Int?
    var body:some View {
        List {
            Group {
            if updates.developerAccessGranted {
                Section {
                    HStack(spacing:8) {
                        Text("Developer mode")
                        Spacer(minLength:8)
                        HStack(spacing:5) {
                            Image(systemName:"lock.open.fill")
                            Text("Open")
                        }.foregroundStyle(.green).fixedSize(horizontal:true,vertical:true)
                    }.frame(minHeight:24).accessibilityElement(children:.combine)
                    Toggle("Folder import (Experimental)",isOn:Binding(get:{model.experimentalFolderImport},set:{model.setExperimentalFolderImport($0)}))
                        .disabled(model.busy || model.useLocalWorker || model.workerOrigin != OnlineNetworkSettings.defaultOrigin)
                    Toggle("Preview non-priority user",isOn:Binding(get:{updates.previewsNonPriority},set:{updates.setNonPriorityPreview($0)}))
                    if updates.previewsNonPriority {
                        Text("Visual preview only.").garlicFont(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("Preview supporter menu",isOn:Binding(get:{updates.supporterPreviewEnabled},set:{updates.setSupporterPreview($0)}))
                    if updates.supporterPreviewEnabled {
                        Picker("Preview plan",selection:$updates.supporterPreviewPlan) {
                            ForEach(SupporterPreviewPlan.allCases,id:\.self){plan in
                                Text(LocalizedStringKey(plan.rawValue)).tag(plan)
                            }
                        }
                        Stepper(value:$updates.supporterPreviewDays,in:0...30) {
                            LabeledContent("Days remaining",value:String(updates.supporterPreviewDays))
                        }
                        Text("Return to Settings to see the supporter preview. Sample data only, no actual priority access or billing changes.").garlicFont(.caption).foregroundStyle(.secondary)
                    }
                    Button {
                        Task {guard updates.developerAccessGranted else{return};await model.refreshAccountStatus(force:true)}
                    } label:{
                        HStack {
                            Label("Test supporter API",systemImage:"antenna.radiowaves.left.and.right")
                            if model.accountStatusLoading {Spacer();ProgressView()}
                        }
                    }.disabled(model.credentials==nil || model.accountStatusLoading)
                    if model.credentials==nil {
                        Text("Authorize GarlicSaves to test the live account API.").garlicFont(.caption).foregroundStyle(.secondary)
                    } else if model.accountStatusLoading {
                        Text("Checking account…").garlicFont(.caption).foregroundStyle(.secondary)
                    } else if let account=model.garlicSavesAccount {
                        Label("Account API responded",systemImage:"checkmark.circle").foregroundStyle(.green)
                            .garlicFont(.caption)
                        LabeledContent("Verified priority") {
                            Text(LocalizedStringKey(account.activePriority() ? "Active" : "Inactive"))
                        }.garlicFont(.caption)
                    } else if model.accountStatusUnavailable {
                        Label("Supporter status unavailable.",systemImage:"exclamationmark.circle")
                            .garlicFont(.caption).foregroundStyle(.orange)
                    }
                    if let date=model.supporterAPICheckedAt {
                        LabeledContent("Last checked") {Text(date,style:.relative)}.garlicFont(.caption).foregroundStyle(.secondary)
                    }
                } header:{Text("Developer tools")} footer:{
                    Text("The live API test reads the authorized account only. The preview does not change your real account or queue speed.")
                }
            }
            Section("Download Saves") {
                Toggle("Experimental download layout",isOn:$experimentalDownloadLayout).disabled(model.downloading || model.busy)
                Text("Try a simpler save picker with a fixed download button and collapsible PSN profiles. Turn this off to return to the original layout.").garlicFont(.caption).foregroundStyle(.secondary)
            }
            Section("Save Editor") {
                Toggle("Enable local save editor",isOn:$experimentalLocalSaveEditor)
                    .disabled(true)
                Text("The local editor runtime is not included in this build.").garlicFont(.caption).foregroundStyle(.secondary)
                Link("Based on Save Garage by NotHGM (https://github.com/NotHGM/save-garage)",destination:URL(string:"https://github.com/NotHGM/save-garage")!)
                if updates.developerAccessGranted && GarlicEditorPythonAvailable() {
                    Button {
                        pythonCheckRunning=true
                        pythonCheckResult=nil
                        Task {
                            let result=await Task.detached(priority:.utility) {
                                GarlicEditorPythonSelfTest()
                            }.value
                            pythonCheckResult=result
                            pythonCheckRunning=false
                        }
                    } label:{
                        HStack {
                            Label("Test embedded Python",systemImage:"checkmark.shield")
                            if pythonCheckRunning {Spacer();ProgressView()}
                        }
                    }.disabled(pythonCheckRunning || model.busy || model.downloading || model.pairing)
                    Text("Runs a local runtime diagnostic without opening the editor or any save.").garlicFont(.caption).foregroundStyle(.secondary)
                    if let result=pythonCheckResult {
                        Label(LocalizedStringKey(result==0 ? "Python runtime and extension checks passed." : result==2 ? "Python initialization failed. Restart the app before testing again." : "Python extension checks failed."),systemImage:result==0 ? "checkmark.circle" : "exclamationmark.circle")
                            .garlicFont(.caption).foregroundStyle(result==0 ? .green : .orange)
                    }
                }
            }
            Section("Processing speed") {
                Picker("Mode",selection:Binding(get:{updates.previewsNonPriority ? .standard : model.processingMode},set:{if !updates.previewsNonPriority {model.setProcessingMode($0)}})) {
                    ForEach(QueueProcessingMode.allCases,id:\.self){mode in Text(LocalizedStringKey(mode.rawValue)).tag(mode)}
                }.pickerStyle(.segmented).disabled(model.busy || model.fastProcessingLocked || updates.previewsNonPriority)
                if !model.useLocalWorker && (model.fastProcessingLocked || updates.previewsNonPriority) {
                    Label("Fast requires priority",systemImage:"lock.fill")
                        .garlicFont(.caption).foregroundStyle(.secondary)
                }
                if !model.useLocalWorker && updates.developerAccessGranted && !updates.previewsNonPriority {
                    if updates.canOverrideFast {
                        Label("Developer Fast override available",systemImage:"checkmark.shield").garlicFont(.caption).foregroundStyle(.green)
                    } else if updates.checkingReadAccess {
                        ProgressView("Verifying GitHub read access…").garlicFont(.caption)
                    } else {
                        Text("A verified GitHub read token is required for the developer override.").garlicFont(.caption).foregroundStyle(.secondary)
                    }
                }
                if !updates.previewsNonPriority && !model.useLocalWorker {
                    if model.manualProcessingMode != nil {
                        Button("Use account default"){model.resetProcessingMode()}.buttonStyle(.borderless).disabled(model.busy)
                    } else {
                        Label("Using account default",systemImage:"checkmark.circle")
                            .garlicFont(.caption).foregroundStyle(.green)
                    }
                }
                Text(model.localized("Account default")+" · "+model.localized((updates.previewsNonPriority ? QueueProcessingMode.standard : model.accountDefaultProcessingMode).rawValue)+(model.hasVerifiedPriority && !updates.previewsNonPriority ? " · "+model.localized("Priority account") : "")).garlicFont(.caption).foregroundStyle(.secondary)
                Text(model.localized(model.useLocalWorker ? "Local JB processing always runs one job at a time." : (!updates.previewsNonPriority && model.processingMode == .fast ? "Rolling queue, up to two jobs with automatic server-error fallback." : "One job at a time."))).garlicFont(.caption).foregroundStyle(.secondary)
            }
            Section("Cache") {
                Button(role:.destructive){cacheAction = .clear} label:{
                    Label("Clear Cache",systemImage:"trash")
                        .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                }.buttonStyle(.borderless).disabled(!model.canClearCache)
                Text("Removes temporary transfer data and cached upload logs. Keeps saves, accounts, pairing and PS5 metadata, so no new browse is required.").garlicFont(.caption).foregroundStyle(.secondary)
                Button(role:.destructive){cacheAction = .resetMetadata} label:{
                    Label("Reset PS5 Metadata",systemImage:"arrow.clockwise")
                        .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                }.buttonStyle(.borderless).disabled(!model.canResetPS5Metadata)
                Text("For upload troubleshooting only. Removes the saved catalogue for the current or last selected PS5. Browse its save list once to restore it.").garlicFont(.caption).foregroundStyle(.secondary)
                if !model.canClearCache {
                    Text("Wait for active work or console discovery to finish.").garlicFont(.caption).foregroundStyle(.secondary)
                } else if !model.canResetPS5Metadata {
                    Text("No PS5 found.").garlicFont(.caption).foregroundStyle(.secondary)
                }
                if !model.cacheStatus.isEmpty {Text(model.localized(privacyMode ? "Hidden in Privacy mode" : model.cacheStatus)).garlicFont(.caption).foregroundStyle(.secondary)}
            }
            Section("Diagnostics") {
                NavigationLink("Upload History"){ReportLogView(model:model,uploadsOnly:true)}
                NavigationLink("Activity log"){ReportLogView(model:model)}
                Picker("Activity log retention",selection:Binding(get:{model.activityLogRetention},set:{model.setActivityLogRetention($0)})) {
                    ForEach(ActivityLogRetention.allCases,id:\.self){policy in
                        Text(LocalizedStringKey(policy.rawValue)).tag(policy)
                    }
                }
                Text("Automatically remove activity logs older than three hours, or keep them until manually cleared. Upload History and saves are unaffected.").garlicFont(.caption).foregroundStyle(.secondary)
            }
            }.listRowBackground(palette.card)
        }.garlicListBackground(palette.background).navigationTitle("Experimental")
        .task(id:scenePhase) {
            guard scenePhase == .active else{return}
            while !Task.isCancelled {
                await model.refreshAccountStatus()
                await model.refreshProcessingLoad()
                do {try await Task.sleep(for:.seconds(300))} catch {return}
            }
        }
        // A single presentation route avoids competing dialogs on the same List.
        .alert(item:$cacheAction) { action in
            switch action {
            case .clear:
                return Alert(title:Text("Clear local cache?"),
                    message:Text("Temporary transfer data and cached upload logs are removed. Your saves, accounts, pairing, PS5 metadata and job history will be kept."),
                    primaryButton:.destructive(Text("Clear Cache")){model.clearLocalCache()},
                    secondaryButton:.cancel(Text("Cancel")))
            case .resetMetadata:
                return Alert(title:Text("Reset PS5 metadata?"),
                    message:Text("Your saves and pairing will be kept. You will need to browse the PS5 save list once before uploading again."),
                    primaryButton:.destructive(Text("Reset PS5 Metadata")){model.resetPS5Metadata()},
                    secondaryButton:.cancel(Text("Cancel")))
            }
        }
    }
}
