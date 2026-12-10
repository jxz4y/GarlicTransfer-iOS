import Foundation
import Darwin
import Security
import SQLite3
import CryptoKit
import GarlicCore

struct ConsoleDownloadProfile: Identifiable, Sendable {
    let id:String
    let name:String
    let accountID:String?
}
struct ConsoleSaveEntry: Identifiable, Sendable {
    let id: UInt32
    let path: String
    let size: Int64
    let ownerName: String
    var titleID:String { path.split(separator:"/").last.map(String.init) ?? "Unknown" }
    var title:String { GameTitles.name(titleID) }
    var owner:String { path.split(separator:"/").dropFirst(2).first.map {String($0).lowercased()} ?? "Unknown" }
}
struct DownloadedFile: Codable, Identifiable, Sendable {
    let id: UUID
    let entryID: UInt32
    let title: String
    let name: String
    let relativePath: String
    let sourcePath: String
    let size: UInt64
    let sha256: String
    let wireHeader: Data
    var ownerName: String? = nil
    // Optional for backwards compatibility with existing download manifests.
    var downloadSelectionID: UUID? = nil
    var downloadedAt: Date? = nil
    var sourceHostID: String? = nil
    var sourceAccountID: String? = nil
    var gameName:String { GameTitles.name(title) }
    var owner:String {sourcePath.split(separator:"/").dropFirst(2).first.map(String.init) ?? "Unknown"}
    var displayOwner:String { ownerName ?? "User \(owner)" }
}
private struct DownloadManifest: Codable {
    let files:[DownloadedFile]
    let finalHeader:Data
}

// This client only reads catalogue/save data and sends the documented
// end-session command when the user explicitly requests it.
private enum TransferHost: Sendable {
    case ipv4(UInt32)
    case linkLocal(Data,UInt32)
}
private enum ConnectFailure: Error { case refused, other(String), handshake(String) }
private final class DownloadChannel: @unchecked Sendable {
    private let fd:Int32
    private var closed=false
    private let keys:WorkerClient.DerivedKeys
    private let version:UInt16
    private var outgoing:UInt64=0
    private var incoming:UInt64=0
    private var sub:UInt8=1
    private init(fd:Int32,keys:WorkerClient.DerivedKeys,version:UInt16) {
        self.fd=fd;self.keys=keys;self.version=version
    }
    func close() {
        guard !closed else{return}
        closed=true
        Darwin.close(fd)
    }
    deinit {close()}
    static func connectSocket(_ host:TransferHost,port:UInt16,local:UInt32) throws -> Int32 {
        let fd:Int32
        switch host {
        case .ipv4: fd=Darwin.socket(AF_INET,SOCK_STREAM,IPPROTO_TCP)
        case .linkLocal: fd=Darwin.socket(AF_INET6,SOCK_STREAM,IPPROTO_TCP)
        }
        guard fd>=0 else {throw NativePairing.error("Open transfer socket")}
        var success=false
        defer {if !success {Darwin.close(fd)}}
        try NativePairing.nonblocking(fd)
        var one:Int32=1
        guard setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,socklen_t(MemoryLayout<Int32>.size))==0 else {throw NativePairing.error("SO_NOSIGPIPE")}
        let rc:Int32
        switch host {
        case .ipv4(let ip):
            try NativePairing.bind(fd,ip:local,port:0)
            var a=NativePairing.address(ip,port:port)
            rc=withUnsafePointer(to:&a){p in p.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size))}}
        case .linkLocal(let ip,let scope):
            var a=sockaddr_in6()
            a.sin6_len=UInt8(MemoryLayout<sockaddr_in6>.size);a.sin6_family=sa_family_t(AF_INET6);a.sin6_port=port.bigEndian;a.sin6_scope_id=scope
            withUnsafeMutableBytes(of:&a.sin6_addr){dst in ip.copyBytes(to:dst)}
            rc=withUnsafePointer(to:&a){p in p.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_in6>.size))}}
        }
        if rc != 0 {
            let initial=errno
            if initial==ECONNREFUSED {throw ConnectFailure.refused}
            guard initial==EINPROGRESS else {throw ConnectFailure.other("TCP \(port): \(String(cString:strerror(initial)))")}
            let deadline=Date().addingTimeInterval(8)
            while Date()<deadline {
                try BlockingIO.checkCancellation()
                var p=pollfd(fd:fd,events:Int16(POLLOUT),revents:0)
                let result=Darwin.poll(&p,1,200)
                if result<0 {if errno==EINTR {continue};throw NativePairing.error("Connect poll")}
                if result>0 {
                    var value:Int32=0,len=socklen_t(MemoryLayout<Int32>.size)
                    guard getsockopt(fd,SOL_SOCKET,SO_ERROR,&value,&len)==0 else {throw NativePairing.error("SO_ERROR")}
                    if value==ECONNREFUSED {throw ConnectFailure.refused}
                    guard value==0 else {throw ConnectFailure.other("TCP \(port): \(String(cString:strerror(value)))")}
                    success=true;return fd
                }
            }
            throw ConnectFailure.other("TCP \(port) connection timed out")
        }
        success=true;return fd
    }
    static func open(fd:Int32,version:UInt16,api:WorkerClient,key:String,report:@escaping @Sendable (String) async -> Void) async throws -> DownloadChannel {
        var owned=true
        defer{if owned{Darwin.close(fd)}}
        let startedAt=Date()
        var challenge=Data(count:16)
        guard challenge.withUnsafeMutableBytes({SecRandomCopyBytes(kSecRandomDefault,16,$0.baseAddress!)})==errSecSuccess else {throw WorkerError.invalid("Session challenge failed")}
        let server:Data
        let helloDeadline=Date().addingTimeInterval(10)
        do {
            try await NativePairing.sendAsync(fd,data:challenge+Data(repeating:0,count:48),deadline:helloDeadline)
            server=Data(try await NativePairing.readAsync(fd,count:64,deadline:helloDeadline).prefix(16))
        } catch is CancellationError {throw CancellationError()}
        catch {throw ConnectFailure.handshake(error.localizedDescription)}
        let deadline=api.downloadKeyDeadline(startedAt:startedAt,helloReceivedAt:Date())
        let keyRequestStarted=ProcessInfo.processInfo.systemUptime
        await report("PS5 handshake received. Requesting session keys…")
        let keys=try await NativePairing.deriveWhileConnected(fd,api:api,client:challenge,server:server,key:key,deadline:deadline,adaptiveDownloadQueue:true,report:report)
        let completionDeadline=api.downloadHandshakeCompletionDeadline(keyDeadline:deadline,keysReceivedAt:Date())
        await report("Session keys received after \(Int(ProcessInfo.processInfo.systemUptime-keyRequestStarted)) seconds. Sending handshake completion…")
        let channel=DownloadChannel(fd:fd,keys:keys,version:version);owned=false
        try await channel.sendRecord(Data(),deadline:completionDeadline)
        await report("Handshake completion sent to PS5.")
        return channel
    }
    private func sendRecord(_ d:Data,deadline:Date)async throws {
        // For an outgoing client, key1/nonce1 are the sending direction.
        let record=try PairingWire.sealRecord(plaintext:d,key:keys.receiveKey,noncePrefix:keys.receiveNonce,sequence:outgoing)
        try await NativePairing.sendAsync(fd,data:record,deadline:deadline);outgoing+=1
    }
    func receiveRecord(deadline:Date,idleTimeout:TimeInterval?=nil)async throws->Data {
        let header=try await NativePairing.readAsync(fd,count:24,deadline:deadline,idleTimeout:idleTimeout)
        let size=try PairingWire.recordSize(header,sequence:incoming)
        let bytes=try await NativePairing.readAsync(fd,count:size+16,deadline:deadline,idleTimeout:idleTimeout)
        let d=try PairingWire.openRecord(header:header,encrypted:bytes,key:keys.sendKey,noncePrefix:keys.sendNonce,sequence:incoming)
        incoming+=1;return d
    }
    func request(_ command:UInt8,body:Data,deadline:Date)async throws->UInt8 {
        let current=sub;sub &+= 1
        try await sendRecord(DownloadWire.request(command,sub:current,version:version,size:body.count),deadline:deadline)
        if !body.isEmpty {try await sendRecord(body,deadline:deadline)}
        return current
    }
    func response(_ command:UInt8,sub:UInt8,limit:Int,deadline:Date)async throws->(UInt32,Data) {
        let header=try await receiveRecord(deadline:deadline)
        let (result,size)=try DownloadWire.response(header,cmd:command,sub:sub,limit:limit)
        var d=Data();d.reserveCapacity(size)
        while d.count<size {
            let chunk=try await receiveRecord(deadline:deadline)
            guard !chunk.isEmpty,chunk.count<=size-d.count else {throw WorkerError.invalid("Transfer response length mismatch")}
            d.append(chunk)
        }
        return (result,d)
    }
}

enum NativeDownload {
    private static func launchAddress(peer:UInt32,local:UInt32)async throws->TransferHost? {
        let fd=try NativePairing.socket(true);defer{Darwin.close(fd)}
        try NativePairing.bind(fd,ip:local,port:0)
        try NativePairing.nonblocking(fd)
        var addr=NativePairing.address(peer,port:1006)
        let rc=withUnsafePointer(to:&addr){p in p.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size))}}
        guard rc==0 else {throw NativePairing.error("DDP route")}
        let deadline=Date().addingTimeInterval(5)
        try await NativePairing.sendAsync(fd,data:Data("LAUNCH4 * HTTP/1.1\ndevice-discovery-protocol-version:00030000\n".utf8),deadline:deadline)
        do {try await BlockingIO.run {try NativePairing.ready(fd,Int16(POLLIN),deadline:deadline)}} catch is CancellationError {throw CancellationError()} catch {return nil}
        var b=[UInt8](repeating:0,count:4096)
        let n=b.withUnsafeMutableBytes{Darwin.recv(fd,$0.baseAddress,$0.count,0)}
        guard n>0 else {return nil}
        let reply=String(decoding:b.prefix(n),as:UTF8.self)
        guard reply.hasPrefix("HTTP/1.1 200") || reply.hasPrefix("HTTP/1.1 620") else {throw WorkerError.invalid("Console declined Data Transfer launch")}
        for line in reply.split(whereSeparator:\.isNewline) where line.hasPrefix("host-address:") {
            let hex=String(line.dropFirst("host-address:".count)).trimmingCharacters(in:.whitespaces)
            guard let ip=PairingWire.hexBytes(hex),ip.count==16 else {continue}
            let bytes=Array(ip),scope=if_nametoindex("en0")
            // Only link-local IPv6 from the already verified console is accepted.
            if bytes[0]==0xfe,bytes[1]&0xc0==0x80,scope>0 {return .linkLocal(ip,scope)}
        }
        return nil
    }
    static func sourcePeerIPv6(peer:UInt32,local:UInt32)async throws->Data? {
        if case .linkLocal(let address,_)? = try await launchAddress(peer:peer,local:local) {
            var normalized=address
            normalized[2]=0;normalized[3]=0
            return normalized
        }
        return nil
    }
    private static func openChannel(hosts:[TransferHost],port:UInt16,local:UInt32,version:UInt16,api:WorkerClient,key:String,retry:Bool,report:@escaping @Sendable (String) async -> Void) async throws -> DownloadChannel {
        let deadline=Date().addingTimeInterval(retry ? 120 : 45)
        var lastError="No response"
        var attempts=0
        repeat {
            for host in hosts {
                try BlockingIO.checkCancellation()
                let fd:Int32
                do {fd=try await BlockingIO.run {try DownloadChannel.connectSocket(host,port:port,local:local)}}
                catch is CancellationError {throw CancellationError()}
                catch ConnectFailure.refused {lastError="Connection refused";continue}
                catch ConnectFailure.other(let detail) {lastError=detail;continue}
                catch {lastError=error.localizedDescription;continue}
                attempts+=1
                await report("TCP \(port) connected. Waiting for console handshake…")
                do {
                    return try await DownloadChannel.open(fd:fd,version:version,api:api,key:key,report:report)
                } catch ConnectFailure.handshake(let detail) {
                    // This is before any worker POST or approval request. Safe to
                    // create a fresh connection or try the other advertised address.
                    lastError=detail
                    await report("TCP \(port) handshake failed: \(detail). Retrying connection…")
                    if !retry && attempts>=3 {break}
                } catch {throw error}
            }
            if !retry && attempts>=3 {break}
            if Date()>=deadline {break}
            await report("Waiting for PS5 port \(port) — \(lastError)")
            try await Task.sleep(for:.seconds(2))
        } while Date()<deadline
        throw WorkerError.invalid("TCP \(port): \(lastError). If the PS5 is still in the previous Data Transfer session, finish or restart it from the console, then reconnect. Pairing approval is retained.")
    }

    private static func catalogue(_ data:Data,folder:URL)throws->(entries:[ConsoleSaveEntry],profiles:[ConsoleDownloadProfile]) {
        guard data.starts(with:Data("SQLite format 3\0".utf8)) else {throw WorkerError.invalid("Console catalogue is not a SQLite database")}
        let url=folder.appendingPathComponent("metadata.db")
        try data.write(to:url,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        var db:OpaquePointer?
        let rc=sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READONLY|SQLITE_OPEN_NOMUTEX,nil)
        defer{if let db {sqlite3_close(db)}}
        guard rc==SQLITE_OK,let db else {throw WorkerError.invalid("Cannot open console catalogue")}
        sqlite3_exec(db,"PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;",nil,nil,nil)
        // Use the same user table as the desktop browser. Never require an
        // account hash/owner match here; the approved catalogue defines access.
        var users:[String:ConsoleDownloadProfile]=[:]
        var userStmt:OpaquePointer?
        if sqlite3_prepare_v2(db,"SELECT * FROM user_info_tbl ORDER BY user_id",-1,&userStmt,nil)==SQLITE_OK,let userStmt {
            defer{sqlite3_finalize(userStmt)}
            var columns:[String:Int32]=[:]
            for column in 0..<sqlite3_column_count(userStmt) {
                if let raw=sqlite3_column_name(userStmt,column) {columns[String(cString:raw).lowercased()]=column}
            }
            func text(_ key:String)->String? {
                guard let column=columns[key],sqlite3_column_type(userStmt,column) != SQLITE_NULL,
                      let value=sqlite3_column_text(userStmt,column),sqlite3_column_bytes(userStmt,column)<=512 else{return nil}
                let result=String(cString:value).trimmingCharacters(in:.whitespacesAndNewlines)
                return result.isEmpty ? nil : result
            }
            while sqlite3_step(userStmt)==SQLITE_ROW,users.count<4096 {
                guard let raw=text("user_id"),let id=ConsoleAccountIdentity.localUserID(raw) else{continue}
                let name=text("user_name") ?? text("online_id") ?? "User "+id
                let account=ConsoleAccountIdentity.workerID(uuid:text("uuid"),numeric:text("account_id"))
                users[id]=ConsoleDownloadProfile(id:id,name:name,accountID:account)
            }
        } else if let userStmt {sqlite3_finalize(userStmt)}
        var stmt:OpaquePointer?
        let sql="SELECT id,path,actual_size FROM dir_entry_info_tbl WHERE target_type=3 ORDER BY id"
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil)==SQLITE_OK,let stmt else {throw WorkerError.invalid("Unsupported console catalogue schema")}
        defer{sqlite3_finalize(stmt)}
        var entries:[ConsoleSaveEntry]=[],seen=Set<UInt32>()
        while true {
            let rc=sqlite3_step(stmt)
            if rc==SQLITE_DONE {break}
            guard rc==SQLITE_ROW else {throw WorkerError.invalid("Cannot read catalogue")}
            let id=sqlite3_column_int64(stmt,0),size=sqlite3_column_int64(stmt,2)
            guard let raw=sqlite3_column_text(stmt,1),sqlite3_column_bytes(stmt,1)<=2048,id>=0,id<=Int64(UInt32.max),size>=0 else {continue}
            let path=String(cString:raw)
            guard path.range(of:"^/user/home/[0-9a-fA-F]{8}/savedata_prospero/PPSA[0-9]{5}/?$",options:.regularExpression) != nil else {continue}
            guard seen.insert(UInt32(id)).inserted,entries.count<10000 else {throw WorkerError.invalid("Invalid or oversized catalogue")}
            let owner=path.split(separator:"/")[2].lowercased()
            if users[owner]==nil {
                users[owner]=ConsoleDownloadProfile(id:owner,name:"User "+owner,accountID:nil)
            }
            entries.append(ConsoleSaveEntry(id:UInt32(id),path:path,size:size,ownerName:users[owner]?.name ?? "User \(owner)"))
        }
        return (entries,users.values.sorted{$0.id<$1.id})
    }
    private static func readCatalogue(_ channel:DownloadChannel,folder:URL,report:@escaping @Sendable (String) async -> Void) async throws->(entries:[ConsoleSaveEntry],profiles:[ConsoleDownloadProfile]) {
        let deadline=Date().addingTimeInterval(600)
        let a=try await channel.request(0xa0,body:PairingWire.le64(11),deadline:deadline)
        while true {
            let (result,_)=try await channel.response(0xa0,sub:a,limit:1024*1024,deadline:deadline)
            if result==0 {break}
            guard result==0x23 else {throw WorkerError.invalid("Preparing saves failed: \(String(result,radix:16))")}
            await report("PS5 preparing save catalogue…")
            try await Task.sleep(for:.milliseconds(250))
        }
        let b=try await channel.request(0xb2,body:DownloadWire.le32(1)+DownloadWire.le32(1),deadline:deadline)
        let (result,data)=try await channel.response(0xb2,sub:b,limit:64*1024*1024,deadline:deadline)
        guard result==0 else {throw WorkerError.invalid("Save catalogue request rejected")}
        return try catalogue(data,folder:folder)
    }
    // Same account-registry field captured by the Windows client (country).
    private static func captureRegions(_ channel:DownloadChannel,entries:[ConsoleSaveEntry],report:@escaping @Sendable(String)async->Void)async throws->[String:Data] {
        var regions:[String:Data]=[:]
        let owners=Set(entries.map{$0.owner.lowercased()}).sorted()
        for owner in owners {
            try BlockingIO.checkCancellation()
            guard let uid=UInt32(owner,radix:16) else{continue}
            let deadline=Date().addingTimeInterval(15)
            let body=DownloadWire.le32(uid)+DownloadWire.le32(0x8c0)+DownloadWire.le32(1)+DownloadWire.le32(0)+PairingWire.le64(3)
            let sub=try await channel.request(0xb5,body:body,deadline:deadline)
            let (result,response)=try await channel.response(0xb5,sub:sub,limit:4096,deadline:deadline)
            if result != 0 {continue}
            guard response.isEmpty else{throw WorkerError.invalid("Unexpected account registry response")}
            let descriptor=try await channel.receiveRecord(deadline:deadline)
            guard descriptor.count==24,DownloadWire.read32(descriptor,0)==0x35525547,
                DownloadWire.read32(descriptor,4)==uid,DownloadWire.read32(descriptor,8)==0x8c0,
                DownloadWire.read32(descriptor,12)==1,let size=PairingWire.read64(descriptor,16),size<=4096 else{throw WorkerError.invalid("Invalid account registry descriptor")}
            var value=Data()
            while value.count<Int(size) {
                let chunk=try await channel.receiveRecord(deadline:deadline)
                guard !chunk.isEmpty,chunk.count<=Int(size)-value.count else{throw WorkerError.invalid("Account registry length mismatch")}
                value.append(chunk)
            }
            let text=value.prefix(while:{$0 != 0})
            if value.count==3,text.count==2,text.allSatisfy({(65...90).contains($0)||(97...122).contains($0)}) {regions[owner]=value}
        }
        await report("Captured original account region for \(regions.count) of \(owners.count) console users.")
        return regions
    }
    private static func download(_ entry:ConsoleSaveEntry,channel:DownloadChannel,root:URL,selectionID:UUID,selectedAt:Date,sourceHostID:String,sourceAccountID:String?,report:@escaping @Sendable (String) async -> Void) async throws->[DownloadedFile] {
        let limit:UInt64=512*1024*1024
        guard UInt64(entry.size)<=limit else {throw WorkerError.invalid("Entry exceeds the 512 MiB download preview limit")}
        let batch=UUID(),folder=root.appendingPathComponent(batch.uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
        var committed=false
        defer{if !committed {try? FileManager.default.removeItem(at:folder)}}
        let deadline=Date().addingTimeInterval(900)
        let sub=try await channel.request(0xb2,body:DownloadWire.le32(2)+DownloadWire.le32(entry.id),deadline:deadline)
        let (result,_)=try await channel.response(0xb2,sub:sub,limit:1024*1024,deadline:deadline)
        guard result==0 else {throw WorkerError.invalid("Download request rejected for \(entry.title)")}
        let payloadEnd=Date().addingTimeInterval(3600)
        var files:[DownloadedFile]=[],total:UInt64=0,paths=Set<String>()
        let started=ProcessInfo.processInfo.systemUptime
        var lastReport=started
        let prefix=entry.path.hasSuffix("/") ? entry.path : entry.path+"/"
        while true {
            try BlockingIO.checkCancellation()
            let header=try await channel.receiveRecord(deadline:payloadEnd,idleTimeout:60)
            let record=try DownloadWire.fileRecord(header,entry:entry.id)
            if record.final {
                guard !files.isEmpty else {throw WorkerError.invalid("PS5 sent no files")}
                let manifest=DownloadManifest(files:files,finalHeader:header)
                try JSONEncoder().encode(manifest).write(to:folder.appendingPathComponent("manifest.json"),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
                committed=true;return files
            }
            guard record.path.hasPrefix(prefix),paths.insert(record.path).inserted,files.count<512,record.size<=limit-total else {throw WorkerError.invalid("Unexpected or oversized save payload")}
            let fileID=UUID(),part=folder.appendingPathComponent(fileID.uuidString+".part"),final=folder.appendingPathComponent(fileID.uuidString)
            guard FileManager.default.createFile(atPath:part.path,contents:nil,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication]) else {throw WorkerError.invalid("Cannot create local save file")}
            let handle=try FileHandle(forWritingTo:part)
            var digest=SHA256(),remaining=record.size
            do {
                defer{try? handle.close()}
                while remaining>0 {
                    try BlockingIO.checkCancellation()
                    let chunk=try await channel.receiveRecord(deadline:payloadEnd,idleTimeout:60)
                    guard !chunk.isEmpty,UInt64(chunk.count)<=remaining else {throw WorkerError.invalid("Save file length mismatch")}
                    try handle.write(contentsOf:chunk);digest.update(data:chunk);remaining-=UInt64(chunk.count)
                    let now=ProcessInfo.processInfo.systemUptime
                    if now-lastReport>=0.25 || remaining==0 {
                        lastReport=now
                        let received=total+record.size-remaining
                        let expected=max(UInt64(entry.size),total+record.size)
                        let progress=TransferEstimate(received:received,expected:expected,elapsed:now-started)
                        let amount=String(format:"%.1f of %.1f MiB",Double(received)/1048576,Double(expected)/1048576)
                        let rate=progress.mibPerSecond.map{String(format:"%.1f MiB/s",$0)} ?? "Measuring speed"
                        let eta=progress.secondsRemaining.map{seconds in
                            seconds>=3600 ? "ETA > 1 hr" : String(format:"ETA %d:%02d",seconds/60,seconds%60)
                        } ?? "ETA —"
                        await report("Downloading \(entry.title): \(amount) · \(rate) · \(eta)")
                    }
                }
                try handle.synchronize()
            }
            try FileManager.default.moveItem(at:part,to:final)
            let hash=digest.finalize().map{String(format:"%02x",Int($0))}.joined()
            files.append(DownloadedFile(id:fileID,entryID:entry.id,title:entry.titleID,name:record.name,relativePath:"Downloads/\(batch.uuidString)/\(fileID.uuidString)",sourcePath:record.path,size:record.size,sha256:hash,wireHeader:header,ownerName:entry.ownerName,downloadSelectionID:selectionID,downloadedAt:selectedAt,sourceHostID:sourceHostID,sourceAccountID:sourceAccountID))
            total+=record.size
        }
    }
    static func run(console:LocatedConsole,approval:Data,hardware:UInt32,root:URL,api:WorkerClient,key:String,report:@escaping @Sendable (String) async -> Void,choose:@escaping @Sendable ([ConsoleSaveEntry],[ConsoleDownloadProfile]) async throws->[UInt32],onDownloaded:@escaping @Sendable ([DownloadedFile]) async -> Void,finish:@escaping @Sendable () async throws -> Bool) async throws {
        let (local,mask)=try LANDiscovery.wifi()
        guard let peer=IPv4DiscoveryScope.parse(console.ip),IPv4DiscoveryScope.allowed(peer,local:local,mask:mask) else {throw WorkerError.invalid("Selected PS5 is no longer on this Wi-Fi network")}
        await report("Verifying paired console…")
        let fresh=try await LANDiscovery.scanAsync(manualIP:console.ip,cachedIP:nil)
        guard fresh.count==1,let match=fresh.first,match.info.hostID.lowercased()==console.info.hostID.lowercased(),match.info.firmware==console.info.firmware else {throw WorkerError.invalid("Console identity changed. Locate your PS5 again.")}
        let version=try DownloadWire.version(match.info.firmware)
        var hosts:[TransferHost]=[]
        if let ipv6=try await launchAddress(peer:peer,local:local) {hosts.append(ipv6)}
        hosts.append(.ipv4(peer))
        let command=try await openChannel(hosts:hosts,port:1004,local:local,version:version,api:api,key:key,retry:false,report:report)
        let power=try DownloadWire.powerBody(approval:approval,hostID:match.info.hostID,firmware:match.info.firmware,hardware:hardware)
        let deadline=Date().addingTimeInterval(310)
        await report("Requesting PS5 transfer approval…")
        let sub=try await command.request(0x91,body:power,deadline:deadline)
        await report("Waiting for PS5 transfer approval response…")
        var (result,_)=try await command.response(0x91,sub:sub,limit:4096,deadline:deadline)
        if result==33 {
            await report("Press the PS5 power button briefly until it beeps, then release. Keep the app open.")
            (result,_)=try await command.response(0x91,sub:sub,limit:4096,deadline:deadline)
        }
        guard result==0 else {throw WorkerError.invalid("PS5 rejected transfer approval: 0x\(String(result,radix:16)). Check hardware setting or pair again.")}
        await report("PS5 transfer approval accepted. Opening data channel…")
        let data=try await openChannel(hosts:hosts,port:1005,local:local,version:version,api:api,key:key,retry:true,report:report)
        let meta=root.appendingPathComponent("catalogue-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(at:meta,withIntermediateDirectories:false,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
        defer{try? FileManager.default.removeItem(at:meta)}
        await report("Reading PS5 save catalogue…")
        let catalogue=try await readCatalogue(data,folder:meta,report:report)
        let entries=catalogue.entries
        // Cache catalogue even if a firmware refuses the optional registry
        // request. If the channel disconnects, do not continue on that socket.
        try ConsoleUploadContext.persist(root:root,host:match.info.hostID,metadata:meta.appendingPathComponent("metadata.db"),regions:[:])
        let regions=try await captureRegions(data,entries:entries,report:report)
        try ConsoleUploadContext.persist(root:root,host:match.info.hostID,metadata:meta.appendingPathComponent("metadata.db"),regions:regions)
        await report("Original console metadata saved privately for uploads.")
        var completed=Set<UInt32>()
        while true {
            await report(completed.isEmpty ? "Select PS5 saves to download." : "Downloaded \(completed.count) game entries. Select more saves or finish the session.")
            let remaining=entries.filter{!completed.contains($0.id)}
            let selected=try await choose(remaining,catalogue.profiles)
            if selected.isEmpty {break}
            let requested=Set(selected)
            guard requested.isSubset(of:Set(remaining.map(\.id))) else {throw WorkerError.invalid("Selected save is no longer available in this session")}
            // Every press of Download gets a distinct ID, even within the same PS5 connection.
            let selectionID=UUID(),selectedAt=Date()
            for entry in remaining where requested.contains(entry.id) {
                let files=try await download(entry,channel:data,root:root,selectionID:selectionID,selectedAt:selectedAt,sourceHostID:match.info.hostID.lowercased(),sourceAccountID:catalogue.profiles.first(where:{$0.id.lowercased()==entry.owner.lowercased()})?.accountID,report:report)
                completed.insert(entry.id)
                await onDownloaded(files)
            }
        }
        // Complete the data connection before asking the command channel to end Data Transfer.
        // The user's finish intent is latched by the model; never replay the end command.
        data.close()
        let closingMessage=await MainActor.run {DeviceCopy.text("Closing download session. Originals are stored on this device.")}
        await report(closingMessage)
        if try await finish() {
            await report("Ending Data Transfer mode, PS5 will reboot.")
            let end=Date().addingTimeInterval(20)
            let sub=try await command.request(0x94,body:PairingWire.le64(0),deadline:end)
            // The console may close the socket as it reboots. No retry is sent.
            let acknowledgement:(UInt32,Data)?
            do {acknowledgement=try await command.response(0x94,sub:sub,limit:4096,deadline:end)}
            catch is CancellationError {throw CancellationError()}
            catch {acknowledgement=nil}
            if let acknowledgement,acknowledgement.0 != 0 {
                throw WorkerError.invalid("PS5 rejected the end-session request. Restart it from the console before reconnecting.")
            }
            await report("End-session request sent. Wait for the PS5 home screen before starting another transfer.")
        }
    }
}
