import SwiftUI
import GarlicCore

@MainActor struct RemoteOracleSettingsView:View {
    @AppStorage("privacyMode") private var privacyMode=false
    @ObservedObject var model:Model
    @State private var server=""
    @State private var message=""
    @State private var confirming=false
    @State private var confirmingFailureReset=false
    @State private var keyDraft=""
    @State private var editingKey=false
    @State private var showingKey=false
    var body:some View {
        Text("Use the official GarlicSaves server or a compatible HTTPS server you trust. Enter the server root URL, not the registration page.").garlicFont(.caption).foregroundStyle(.secondary)
        if !model.officialHostedQueue {
            Text("Hosted saves are submitted individually on custom servers.").garlicFont(.caption).foregroundStyle(.secondary)
        }
        PrivacyTextField("Server URL",text:$server).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            .onAppear{server=model.workerOrigin.absoluteString}
            .alert("Change worker server?",isPresented:$confirming) {
                Button("Save"){do{try model.setWorkerOrigin(server);server=model.workerOrigin.absoluteString;keyDraft="";editingKey=false;showingKey=false;message="Server saved."}catch{message=error.localizedDescription}}
                Button("Cancel",role:.cancel){server=model.workerOrigin.absoluteString}
            } message:{Text("Only use a server you trust with your save files. Each server has separate authorization. Your existing key is not sent to another server.")}
        Button("Save server"){confirming=true}.disabled(!model.canChangeWorkerOrigin || (try? OnlineNetworkSettings.origin(server))==model.workerOrigin || (try? OnlineNetworkSettings.origin(server))==nil)
        Button("Restore default server"){server=OnlineNetworkSettings.defaultOrigin.absoluteString;confirming=true}.disabled(!model.canChangeWorkerOrigin || model.workerOrigin==OnlineNetworkSettings.defaultOrigin)
        if (try? OnlineNetworkSettings.origin(server))==nil {
            Text("Enter a valid HTTPS server root URL.").garlicFont(.caption).foregroundStyle(.secondary)
        }
        DisclosureGroup("Advanced server key") {
        LabeledContent("Server key",value:model.credentials==nil ? model.localized("Not configured") : "••••••••••••")
        if editingKey {
            HStack {
                Group {
                    if showingKey && !privacyMode {TextField("Server key",text:$keyDraft)}
                    else {SecureField("Server key",text:$keyDraft)}
                }.textInputAutocapitalization(.never).autocorrectionDisabled()
                if !privacyMode {Button {showingKey.toggle()} label:{Image(systemName:showingKey ? "eye.slash" : "eye")}.buttonStyle(.borderless).accessibilityLabel(Text(model.localized(showingKey ? "Hide server key" : "Show server key")))}
            }.disabled(!model.canChangeWorkerOrigin)
            Button("Save server key"){
                do {try model.setManualWorkerKey(keyDraft);keyDraft="";editingKey=false;showingKey=false;message="Manual server key saved. Not yet verified by the server."}
                catch {message=error.localizedDescription}
            }.disabled(!model.canChangeWorkerOrigin || server != model.workerOrigin.absoluteString || keyDraft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            Button("Cancel editing",role:.cancel){keyDraft="";editingKey=false;showingKey=false}
        } else {
            Button("Edit server key"){keyDraft=model.credentials?.worker_key ?? "";editingKey=true;showingKey=false}.disabled(!model.canChangeWorkerOrigin || server != model.workerOrigin.absoluteString)
        }
        }
        if !message.isEmpty {Text(model.localized(privacyMode ? "Hidden in Privacy mode" : message)).garlicFont(.caption).foregroundStyle(.secondary)}
        if let reason=model.hostedServerChangeBlockReason {
            Text(model.localized(reason)).garlicFont(.caption).foregroundStyle(.secondary)
            let blockers=model.hostedServerBlockingItems
            ForEach(["decrypt","encrypt","resign"],id:\.self) { operation in
                let count=blockers.filter{$0.operation.rawValue==operation}.count
                if count>0 {
                    LabeledContent(model.localized(operation.capitalized),value:count.formatted())
                        .garlicFont(.caption)
                }
            }
            if model.canRequeueHostedServerFailures {
                Button("Requeue failed saves"){confirmingFailureReset=true}
                    .confirmationDialog("Requeue failed saves?",isPresented:$confirmingFailureReset,titleVisibility:.visible) {
                        Button("Requeue failed saves") {
                            do {try model.requeueHostedServerFailures();message=""}
                            catch {message=error.localizedDescription}
                        }
                        Button("Cancel",role:.cancel){}
                    } message:{
                        Text("Original files are kept. No jobs will be submitted until you manually start the queue.")
                    }
            }
        }
    }
}
@MainActor struct OnlineProxyView:View {
    @AppStorage("privacyMode") private var privacyMode=false
    @ObservedObject var model:Model
    @State private var draft=""
    @State private var message=""
    @State private var testing=false
    @State private var tested:String?
    var body:some View {
        Group {
                PrivacyTextField("http://127.0.0.1:7890",text:$draft).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().disabled(testing || model.busy)
                    .onAppear{draft=model.proxyAddress}
                Text("Optional HTTP, HTTPS or SOCKS5 proxy for in-app authorization requests, online save tools and update checks. PS5 transfers stay on the local network. Blank uses iOS networking defaults.").garlicFont(.caption).foregroundStyle(.secondary)
                Button("Test proxy"){test()}.disabled(testing || model.busy)
                if testing {ProgressView()}
                Button("Save proxy"){
                    do {try model.setOnlineProxy(draft);draft=model.proxyAddress;message="Proxy saved."}
                    catch {message=error.localizedDescription}
                }.disabled(testing || model.busy || (!draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && tested != draft))
                Button("Clear proxy",role:.destructive){
                    do {try model.setOnlineProxy("");draft="";tested=nil;message="Proxy cleared."}
                    catch {message=error.localizedDescription}
                }.disabled(testing || model.busy)
                if !message.isEmpty {Text(model.localized(privacyMode ? "Hidden in Privacy mode" : message)).garlicFont(.caption).foregroundStyle(.secondary)}
                Text("Only unauthenticated proxies are supported. External Safari and signing apps use their own network settings.").garlicFont(.caption).foregroundStyle(.secondary)
        }
    }
    private func test() {
        let candidate=draft
        let origin=model.workerOrigin
        testing=true;tested=nil;message=""
        Task {
            defer{testing=false}
            do {
                let proxy=try OnlineNetworkSettings.proxy(candidate)
                try await WorkerClient(origin:origin,proxy:proxy).testConnection()
                tested=candidate;message="Server reachable. You can save this proxy."
            } catch {message="Connection test failed. Check the proxy address and server connectivity."}
        }
    }
}
@MainActor struct LanguageSettingsView:View {
    @Environment(\.garlicScreenPalette) private var palette
    @ObservedObject var model:Model
    var body:some View {
        List {
            Group {
            Section("Language") {
                languageButton("auto",name:model.localized("Automatic (system language)"))
                languageButton("en",name:"English")
                languageButton("es",name:"Español")
                languageButton("fr",name:"Français")
                languageButton("pt-BR",name:"Português (Brasil)")
                languageButton("zh-Hans",name:"简体中文")
                Text("Common app messages are translated. Original server and system diagnostics may remain in their original language.").garlicFont(.caption).foregroundStyle(.secondary)
            }
            }.listRowBackground(palette.card)
        }.garlicListBackground(palette.background).navigationTitle("Language")
    }
    private func languageButton(_ code:String,name:String)->some View {
        Button {
            model.setUILanguage(code)
        } label:{
            HStack {
                Text(verbatim:name).foregroundStyle(.primary)
                Spacer()
                if model.uiLanguage==code {
                    Image(systemName:"checkmark")
                }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityAddTraits(model.uiLanguage==code ? .isSelected : [])
    }
}
