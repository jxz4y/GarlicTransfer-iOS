import SwiftUI
import Charts
import GarlicCore

@MainActor final class GarlicStatsStore:ObservableObject {
    static let shared=GarlicStatsStore()
    private static let cacheKey="garlic.stats.api.snapshot.v2"
    private static let attemptKey="garlic.stats.api.lastAttempt.v2"
    private static let congestionKey="garlic.stats.congested.v1"
    @Published private(set) var congested=UserDefaults.standard.bool(forKey:GarlicStatsStore.congestionKey)
    func loadAvailable(at now:Date=Date())->Bool {
        guard !loading,let timestamp=queueSnapshot?.updatedAt ?? (unavailable ? nil : snapshot?.updatedAt) else{return false}
        return ServerLoadPolicy.fresh(timestamp:timestamp,now:now)
    }
    private let url=URL(string:"https://garlicsaves.com/api/v1/stats")!
    @Published private(set) var snapshot:GarlicStatsSnapshot?
    @Published private(set) var queueSnapshot:TransferOracleQueueSnapshot?
    @Published private(set) var loading=false
    @Published private(set) var unavailable=false
    private var lastAttempt:Date?
    private init(){
        if let data=UserDefaults.standard.data(forKey:Self.cacheKey) {
            snapshot=try? GarlicStatsSnapshot.parse(data)
            queueSnapshot=try? TransferOracleQueueSnapshot.parse(data)
        }
        lastAttempt=UserDefaults.standard.object(forKey:Self.attemptKey) as? Date
        if let snapshot,ServerLoadPolicy.fresh(timestamp:snapshot.updatedAt,now:Date()) {
            congested=ServerLoadPolicy.congested(queued:snapshot.queued,workers:snapshot.workersOnline,previouslyCongested:congested)
        }
    }
    static let dashboardRefreshInterval:TimeInterval=30
    func refreshAllowed(at now:Date,minimumInterval:TimeInterval=300)->Bool {
        guard !loading else{return false}
        return refreshDelay(at:now,minimumInterval:minimumInterval)==0
    }
    func refreshDelay(at now:Date,minimumInterval:TimeInterval)->TimeInterval {
        if loading {return 1}
        guard let lastAttempt else{return 0}
        let elapsed=now.timeIntervalSince(lastAttempt)
        return elapsed<0 ? 0 : max(0,minimumInterval-elapsed)
    }
    func refresh(minimumInterval:TimeInterval=300,force:Bool=false)async {
        guard !Task.isCancelled,!loading,force || refreshAllowed(at:Date(),minimumInterval:minimumInterval) else{return}
        let start=Date()
        lastAttempt=start;UserDefaults.standard.set(start,forKey:Self.attemptKey)
        loading=true
        defer{loading=false}
        let configuration=URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies=false
        configuration.httpCookieStorage=nil
        configuration.urlCredentialStorage=nil
        configuration.timeoutIntervalForRequest=20
        configuration.timeoutIntervalForResource=25
        let session=URLSession(configuration:configuration)
        defer{session.invalidateAndCancel()}
        do {
            var request=URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:20)
            request.setValue("application/json",forHTTPHeaderField:"Accept")
            let (data,response)=try await session.data(for:request)
            try Task.checkCancellation()
            guard let http=response as? HTTPURLResponse,http.statusCode==200,
                  http.url?.scheme=="https",
                  ["garlicsaves.com","www.garlicsaves.com"].contains(http.url?.host?.lowercased() ?? ""),
                  http.url?.path=="/api/v1/stats" || http.url?.path=="/api/v1/stats/",
                  data.count<=2*1024*1024 else{
                unavailable=true;return
            }
            let result=try await Task.detached(priority:.utility){
                (try TransferOracleQueueSnapshot.parse(data),try? GarlicStatsSnapshot.parse(data))
            }.value
            try Task.checkCancellation()
            let queue=result.0
            queueSnapshot=queue
            if ServerLoadPolicy.fresh(timestamp:queue.updatedAt,now:Date()) {
                congested=ServerLoadPolicy.congested(queued:queue.queued,workers:queue.workersOnline,previouslyCongested:congested)
                UserDefaults.standard.set(congested,forKey:Self.congestionKey)
            }
            unavailable=result.1==nil
            if let complete=result.1 {
                snapshot=complete
                if let encoded=try? JSONEncoder().encode(complete){UserDefaults.standard.set(encoded,forKey:Self.cacheKey)}
            }
        } catch is CancellationError {} catch {if !Task.isCancelled {unavailable=true;queueSnapshot=nil}}
    }
}

@MainActor struct GarlicSavesStatsDashboard:View {
    let accent:Color
    let surface:Color
    let background:Color
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var store=GarlicStatsStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var now=Date()
    @State private var refreshGeneration=0
    private struct RefreshContext:Equatable {
        let phase:ScenePhase
        let generation:Int
    }
    private var refreshContext:RefreshContext {RefreshContext(phase:scenePhase,generation:refreshGeneration)}
    private func refreshWhileOpen()async {
        guard scenePhase == .active else{return}
        let interval=GarlicStatsStore.dashboardRefreshInterval
        var first=true
        while !Task.isCancelled {
            now=Date()
            await store.refresh(minimumInterval:interval,force:first && (refreshGeneration>0 || store.snapshot==nil))
            first=false
            guard !Task.isCancelled else{return}
            now=Date()
            let delay=max(0.1,min(15,store.refreshDelay(at:now,minimumInterval:interval)))
            do {try await Task.sleep(for:.seconds(delay))} catch {return}
        }
    }
    private var columns:[GridItem] {
        Array(repeating:GridItem(.flexible(),spacing:8),count:dynamicTypeSize.isAccessibilitySize ? 1 : 3)
    }
    private struct Metric:Identifiable {
        let label:String
        let value:String
        let icon:String
        var id:String {label}
    }
    private func metrics(_ s:GarlicStatsSnapshot)->[Metric] {
        [
            .init(label:"Queued",value:(store.queueSnapshot?.queued ?? s.queued).formatted(),icon:"square.stack"),
            .init(label:"Workers online",value:(store.queueSnapshot?.workersOnline ?? s.workersOnline).formatted(),icon:"cpu"),
            .init(label:"Total users",value:s.totalUsers.formatted(),icon:"person.2"),
            .init(label:"Online now",value:s.onlineNow.formatted(),icon:"waveform.path"),
            .init(label:"Users / day",value:s.usersPerDay.formatted(.number.precision(.fractionLength(1))),icon:"person.crop.circle"),
            .init(label:"Completed saves / min",value:s.stats.spm.formatted(.number.precision(.fractionLength(1))),icon:"bolt.fill"),
            .init(label:"Save submissions / min",value:s.saveSubmissionsPerMin.map{$0.formatted(.number.precision(.fractionLength(1)))} ?? "—",icon:"square.and.arrow.up"),
            .init(label:"PPR submissions / min",value:s.pprSubmissionsPerMin.map{$0.formatted(.number.precision(.fractionLength(1)))} ?? "—",icon:"key"),
            .init(label:"Success rate",value:s.stats.rate,icon:"checkmark.shield"),
            .init(label:"Total jobs",value:s.stats.total.formatted(),icon:"externaldrive"),
            .init(label:"Weekly active users",value:s.wau.formatted(),icon:"person.2.wave.2")
        ]
    }
    private func showsOperation(_ operation:String)->Bool {
        !["reregion","save-swap","quickcodes"].contains(operation)
    }
    private func operationLabel(_ operation:String)->String {
        switch operation {
        case "ppr_derive":return "PPR Derive"
        case "decrypt":return "Decrypt"
        case "encrypt":return "Encrypt"
        case "resign":return "Resign"
        case "convert":return "Convert"
        case "createsave":return "Create Save"
        case "reregion":return "ReRegion"
        case "retired_notice":return "Retired notice"
        case "save-swap":return "Save swap"
        case "quickcodes":return "Quick Codes"
        default:return operation
        }
    }
    private var panelShape:RoundedRectangle {RoundedRectangle(cornerRadius:14)}
    var body:some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:16) {
                    if let q=store.queueSnapshot,store.snapshot==nil || store.unavailable || q.freeQueued != nil || q.freeQueueClosed != nil {
                        VStack(alignment:.leading,spacing:8) {
                            if store.snapshot==nil || store.unavailable {
                                LabeledContent("Queued",value:q.queued.formatted())
                                LabeledContent("Workers online",value:q.workersOnline.formatted())
                            }
                            let closed=FreeQueuePolicy.freshClosure(q.freeQueueClosed,timestamp:q.updatedAt,now:now)
                            let free=FreeQueuePolicy.freshCount(q.freeQueued,timestamp:q.updatedAt,now:now)
                            let blocked=FreeQueuePolicy.capacityBlocked(freeCount:free,closed:closed)
                            if closed != nil || free != nil {
                                Label(LocalizedStringKey(closed == true ? "Free queue closed" : (blocked ? "Free queue is full" : "Free queue limit")),systemImage:"tray.full")
                                    .foregroundStyle(blocked ? Color.orange : accent)
                            }
                            if let free {
                                Text("\(free) / \(FreeQueuePolicy.limit) jobs queued").monospacedDigit()
                                ProgressView(value:Double(min(free,FreeQueuePolicy.limit)),total:Double(FreeQueuePolicy.limit)).tint(blocked ? Color.orange : accent)
                            }
                            if FreeQueuePolicy.freshCount(0,timestamp:q.updatedAt,now:now)==nil {Text("Queue data may be out of date").foregroundStyle(.secondary)}
                        }.garlicFont(.subheadline).padding(12).background(surface,in:panelShape)
                    }
                    if let s=store.snapshot {
                        HStack {
                            Label(LocalizedStringKey(store.unavailable ? "Cached statistics" : "API statistics"),systemImage:store.unavailable ? "clock" : "chart.bar.xaxis").foregroundStyle(accent)
                            Spacer()
                            Text(s.updatedAt,style:.relative)
                        }.garlicFont(.caption).foregroundStyle(.secondary)
                        if now.timeIntervalSince(s.updatedAt)>=300 {
                            Label("Cached statistics",systemImage:"clock").garlicFont(.caption).foregroundStyle(.secondary)
                        }
                        LazyVGrid(columns:columns,spacing:8) {
                            ForEach(metrics(s)){metric in
                                VStack(alignment:.leading,spacing:6) {
                                    Image(systemName:metric.icon).garlicFont(.caption).foregroundStyle(accent).accessibilityHidden(true)
                                    Text(metric.value).font(.headline.monospacedDigit()).foregroundStyle(accent)
                                        .minimumScaleFactor(0.6).lineLimit(1)
                                    Text(LocalizedStringKey(metric.label)).garlicFont(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal:false,vertical:true)
                                }.frame(maxWidth:.infinity,minHeight:88,alignment:.leading)
                                    .padding(10).background(surface,in:panelShape).accessibilityElement(children:.combine)
                            }
                        }
                        if s.opStats.contains(where:{showsOperation($0.operation)}) {
                            operationPanel(s)
                        }
                    } else if store.loading {
                        ProgressView("Loading statistics…").frame(maxWidth:.infinity).padding()
                    } else {
                        if store.queueSnapshot==nil {Text("Statistics unavailable").garlicFont(.headline)}
                    }
                    if store.unavailable {
                        Text("Unable to load statistics. Cached values are kept when available.").garlicFont(.caption).foregroundStyle(.orange)
                    }
                    Button {refreshGeneration &+= 1} label:{
                        Label("Refresh statistics",systemImage:"arrow.clockwise").frame(maxWidth:.infinity).padding(.vertical,5)
                    }.buttonStyle(.bordered).disabled(scenePhase != .active || store.loading)
                    Text("Automatically refreshes every 30 seconds while open.").garlicFont(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth:.infinity)
                    Text("Historical activity is not included in the current API.").garlicFont(.caption).foregroundStyle(.secondary)
                    Link("Open full statistics",destination:URL(string:"https://garlicsaves.com/stats")!).garlicFont(.caption)
                }.padding(14).frame(maxWidth:650).frame(maxWidth:.infinity)
            }.background(background.ignoresSafeArea())
                .navigationTitle("GarlicSaves Stats").navigationBarTitleDisplayMode(.inline)
                .toolbar{ToolbarItem(placement:.cancellationAction){Button("Done"){dismiss()}}}
                .task(id:refreshContext){await refreshWhileOpen()}
        }.tint(accent)
    }
    private func operationPanel(_ s:GarlicStatsSnapshot)->some View {
        let visibleOperations=s.opStats.filter{showsOperation($0.operation)}
        let maxCount=CGFloat(max(1,visibleOperations.map(\.totalCount).max() ?? 1))
        return VStack(alignment:.leading,spacing:14) {
            Text("Jobs by operation").garlicFont(.headline)
            ForEach(visibleOperations.sorted{$0.totalCount>$1.totalCount}){op in
                VStack(alignment:.leading,spacing:5) {
                    HStack {
                        Text(LocalizedStringKey(operationLabel(op.operation))).garlicFont(.subheadline)
                        Spacer()
                        Text(op.totalCount,format:.number).font(.caption.monospacedDigit()).foregroundStyle(accent)
                    }
                    GeometryReader {geo in
                        ZStack(alignment:.leading) {
                            Capsule().fill(accent.opacity(0.12))
                            Capsule().fill(accent).frame(width:geo.size.width*CGFloat(op.totalCount)/maxCount)
                        }
                    }.frame(height:8).accessibilityHidden(true)
                    HStack {
                        Text("Done: \(op.doneCount.formatted())")
                        Spacer()
                        Text("Failed: \(op.failedCount.formatted())")
                        Text(op.rate).monospacedDigit().foregroundStyle(accent)
                    }.garlicFont(.caption2).foregroundStyle(.secondary)
                }.accessibilityElement(children:.combine)
            }
        }.padding(14).background(surface,in:panelShape)
    }
}
