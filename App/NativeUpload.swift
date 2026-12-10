import Foundation
import Darwin
import Security
import CryptoKit
import GarlicCore

private struct SourceHeader {
    let cmd:UInt8
    let sub:UInt8
    let version:UInt16
    let size:Int
    init(_ data:Data)throws {
        let b=Array(data)
        guard b.count==16,let size=PairingWire.read64(data,8),size<=4_000_000 else{throw WorkerError.invalid("Invalid source command header")}
        cmd=b[0];sub=b[1];version=UInt16(b[2]) | UInt16(b[3])<<8;self.size=Int(size)
    }
    var summary:String {String(format:"cmd=0x%02x sub=%d version=0x%04x body=%d",Int(cmd),Int(sub),Int(version),size)}
    func response(_ result:UInt32,_ size:Int)->Data {
        Data([cmd,sub])+DownloadWire.le16(version)+DownloadWire.le32(result)+PairingWire.le64(UInt64(size))
    }
}
private final class SourceRecords {
    let fd:Int32
    let keys:WorkerClient.DerivedKeys
    var rx:UInt64=0,tx:UInt64=0
    init(_ fd:Int32,_ keys:WorkerClient.DerivedKeys){self.fd=fd;self.keys=keys}
    static func open(_ fd:Int32,command:Bool,api:WorkerClient,key:String,state:SourceState,report:@escaping @Sendable(String)async->Void)async throws->SourceRecords {
        try NativePairing.nonblocking(fd)
        var one:Int32=1
        guard setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,socklen_t(MemoryLayout<Int32>.size))==0 else{throw NativePairing.error("Upload SO_NOSIGPIPE")}
        var random=Data(count:16)
        guard random.withUnsafeMutableBytes({SecRandomCopyBytes(kSecRandomDefault,16,$0.baseAddress!)})==errSecSuccess else{throw WorkerError.invalid("Upload challenge generation failed")}
        let end=Date().addingTimeInterval(180)
        let helloEnd=Date().addingTimeInterval(12)
        let channel=command ? "Command" : "Data"
        await report("[\(channel)] TCP accepted, starting handshake.")
        let client:Data
        if command {
            await report("[Command] Sending source hello, expecting 64-byte console hello.")
            try await NativePairing.sendAsync(fd,data:random+Data(repeating:0,count:48),deadline:helloEnd)
            client=Data(try await NativePairing.readAsync(fd,count:64,deadline:helloEnd).prefix(16))
        } else {
            await report("[Data] Waiting for 64-byte console hello.")
            client=Data(try await NativePairing.readAsync(fd,count:64,deadline:helloEnd).prefix(16))
            try await NativePairing.sendAsync(fd,data:random+Data(repeating:0,count:48),deadline:helloEnd)
        }
        await report("[\(channel)] Hello exchanged, requesting session keys.")
        let started=Date()
        await state.beginKeys()
        let keys:WorkerClient.DerivedKeys
        do {
            keys=try await NativePairing.deriveWhileConnected(fd,api:api,client:client,server:random,key:key,deadline:end,report:{message in await report("[\(channel)] "+message)})
            await state.endKeys()
        } catch {
            await state.endKeys()
            throw error
        }
        await report("[\(channel)] Session keys received after \(Int(Date().timeIntervalSince(started)))s, authenticating completion.")
        let records=SourceRecords(fd,keys)
        guard try await records.receive(end).isEmpty else{throw WorkerError.invalid("Unexpected source handshake completion")}
        await report("[\(channel)] Encrypted handshake completed.")
        return records
    }
    func receive(_ end:Date,idleTimeout:TimeInterval?=nil)async throws->Data {
        let header:Data
        if let idleTimeout {
            header=try await NativePairing.readAsync(fd,count:24,deadline:end,idleTimeout:idleTimeout)
        } else {
            // The command channel can legitimately remain quiet while the data
            // channel transfers images. Bound partial records, not that wait.
            // Before payload starts, the parent approval/idle watchdog is active.
            let first=try await NativePairing.readAsync(fd,count:1,deadline:end)
            do {
                header=first + (try await NativePairing.readAsync(fd,count:23,deadline:end,idleTimeout:60))
            } catch let closed as NativePairing.SocketClosed {
                // EOF after the first byte is not a clean record-boundary EOF.
                throw NativePairing.SocketClosed(detail:closed.detail)
            }
        }
        let count=try PairingWire.recordSize(header,sequence:rx)
        let body:Data
        do {body=try await NativePairing.readAsync(fd,count:count+16,deadline:end,idleTimeout:idleTimeout ?? 60)}
        catch let closed as NativePairing.SocketClosed {throw NativePairing.SocketClosed(detail:closed.detail)}
        let data=try PairingWire.openRecord(header:header,encrypted:body,key:keys.receiveKey,noncePrefix:keys.receiveNonce,sequence:rx)
        rx+=1;return data
    }
    func send(_ data:Data,_ end:Date)async throws {
        let record=try PairingWire.sealRecord(plaintext:data,key:keys.sendKey,noncePrefix:keys.sendNonce,sequence:tx)
        try await NativePairing.sendAsync(fd,data:record,deadline:end,idleTimeout:60);tx+=1
    }
    func body(_ n:Int,_ end:Date)async throws->Data {
        var out=Data()
        while out.count<n {
            let chunk:Data
            do {chunk=try await receive(end,idleTimeout:60)}
            catch let closed as NativePairing.SocketClosed {throw NativePairing.SocketClosed(detail:closed.detail)}
            guard !chunk.isEmpty,chunk.count<=n-out.count else{throw WorkerError.invalid("Upload request length mismatch")}
            out.append(chunk)
        }
        return out
    }
    func response(_ h:SourceHeader,_ result:UInt32=0,_ body:Data=Data(),declared:Int?=nil,end:Date)async throws {
        try await send(h.response(result,declared ?? body.count),end)
        var offset=0
        while offset<body.count {
            let n=min(0x200000,body.count-offset)
            try await send(Data(body.dropFirst(offset).prefix(n)),end);offset+=n
        }
    }
}

private actor SourceState {
    private var idle=UploadIdleWatch()
    func activity(){idle.activity(at:ProcessInfo.processInfo.systemUptime)}
    func beginKeys(){idle.beginKeys()}
    func endKeys(){idle.endKeys(at:ProcessInfo.processInfo.systemUptime)}
    func idleDecision()->UploadIdleWatch.Decision{idle.check(at:ProcessInfo.processInfo.systemUptime)}
    var approved=false
    var dataFinished=false
    var commandFinished=false
    private var commandEndAcknowledged=false
    private var payloadStarted=false
    private var sentImages=0
    private var sentBytes:UInt64=0
    private var finalSent=false
    func imageSent(_ bytes:UInt64){sentImages+=1;sentBytes+=bytes}
    func markFinalSent(){finalSent=true}
    func progress()->(Int,UInt64,Bool){(sentImages,sentBytes,finalSent)}
    func beginPayload()->Bool {
        guard !payloadStarted else{return false}
        payloadStarted=true;idle.beginPayload();return true
    }
    func hasStartedPayload()->Bool{payloadStarted}
    func authorize(){approved=true}
    func isApproved()->Bool{approved}
    func finishData(){dataFinished=true}
    func finishCommand(){commandFinished=true}
    func acknowledgeCommandEnd(){commandEndAcknowledged=true;commandFinished=true}
    func hasCommandEndAcknowledgement()->Bool{commandEndAcknowledged}
    func completion(expectedImages:Int,expectedBytes:UInt64,cleanDataEOF:Bool)->UploadCompletion {
        UploadCompletion.classify(sentImages:sentImages,expectedImages:expectedImages,sentBytes:sentBytes,expectedBytes:expectedBytes,finalSent:finalSent,dataAcknowledged:dataFinished,commandAcknowledged:commandEndAcknowledged,cleanDataEOF:cleanDataEOF)
    }
    func done()->Bool{dataFinished && commandFinished}
    func payloadComplete()->Bool{dataFinished}
}

enum NativeUpload {
    private static let sourceID="020000000001"
    private struct Payload:Decodable,Sendable {
        let path:String
        let file:String
        let size:UInt64
        let sha256:String
        let header:String
    }
    private struct Entry:Decodable,Sendable {
        let files:[Payload]
        let final_header:String
    }
    private struct Snapshot:Sendable {
        let metadata:Data
        let manifest:Entry
        let folder:URL
        let userID:UInt32
        let user:String
        let bytes:UInt64
        let entry:UInt32
        let login:String
        let region:Data?
    }
    private static func snapshot(_ package:PreparedUpload)throws->Snapshot {
        let entry=package.entryID
        let fm=FileManager.default
        let folder=package.root.appendingPathComponent("assets").appendingPathComponent(String(entry))
        let manifestURL=package.root.appendingPathComponent("metadata.manifest.json")
        let manifestSize=try manifestURL.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard manifestSize>0,manifestSize<=4*1024*1024,
              let manifest=try JSONDecoder().decode([String:Entry].self,from:Data(contentsOf:manifestURL))[String(entry)],
              manifest.files.count==package.count,manifest.files.count<=512,
              let final=PairingWire.hexBytes(manifest.final_header),
              try DownloadWire.fileRecord(final,entry:entry).final else{throw WorkerError.invalid("Invalid prepared manifest")}
        var names=Set<String>(),total:UInt64=0,uid:UInt32?
        for item in manifest.files {
            try Task.checkCancellation()
            guard let header=PairingWire.hexBytes(item.header),try UploadWire.validateRestoredRecord(header,entry:entry,path:item.path,size:item.size),
                  item.file==item.path.split(separator:"/").last.map(String.init),names.insert(item.file.lowercased()).inserted,
                  UploadWire.supportsImageSize(item.size),item.size<=512*1024*1024-total,
                  let user=UInt32(item.path.split(separator:"/")[2],radix:16),
                  item.path.split(separator:"/")[4]==Substring(package.title) else{throw WorkerError.invalid("Prepared upload file record mismatch")}
            if let uid,uid != user {throw WorkerError.invalid("Prepared upload mixes console users")}
            uid=user
            let url=folder.appendingPathComponent(item.file)
            let v=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            guard v.isRegularFile==true,v.isSymbolicLink != true,let count=v.fileSize,count>=0,UInt64(count)==item.size else{throw WorkerError.invalid("Prepared upload image changed")}
            _=try DiskSaveIO.verifyDownloadedCopy(url,size:item.size,sha256:item.sha256)
            total+=item.size
        }
        guard total==package.bytes,let uid else{throw WorkerError.invalid("Prepared upload total mismatch")}
        let metadataURL=package.root.appendingPathComponent("metadata.db")
        let size=try metadataURL.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard size>0,size<=64*1024*1024,fm.fileExists(atPath:metadataURL.path) else{throw WorkerError.invalid("Missing prepared catalogue")}
        let data=try Data(contentsOf:metadataURL,options:.mappedIfSafe)
        guard data.starts(with:Data("SQLite format 3\0".utf8)) else{throw WorkerError.invalid("Invalid prepared catalogue")}
        return Snapshot(metadata:data,manifest:manifest,folder:folder,userID:uid,user:package.user,bytes:total,entry:entry,login:package.login,region:package.region)
    }
    private static func listener(_ local:UInt32,_ port:UInt16,udp:Bool=false)throws->Int32 {
        let fd=try NativePairing.socket(udp)
        do {
            try NativePairing.bind(fd,ip:udp ? 0 : local,port:port)
            try NativePairing.nonblocking(fd)
            if !udp, Darwin.listen(fd,1) != 0 {throw NativePairing.error("Upload listen port \(port)")}
            return fd
        } catch {Darwin.close(fd);throw error}
    }
    private static func localIPv6()->(Data,UInt32)? {
        var head:UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head)==0,let first=head else{return nil}
        defer{freeifaddrs(first)}
        var next:UnsafeMutablePointer<ifaddrs>?=first
        while let p=next {
            let v=p.pointee;next=v.ifa_next
            guard String(cString:v.ifa_name)=="en0",let addr=v.ifa_addr,addr.pointee.sa_family==sa_family_t(AF_INET6) else{continue}
            var a=addr.withMemoryRebound(to:sockaddr_in6.self,capacity:1){$0.pointee}
            let bytes=withUnsafeBytes(of:&a.sin6_addr){Data($0)}
            guard bytes.count==16,bytes[0]==0xfe,bytes[1]&0xc0==0x80 else{continue}
            var normalized=bytes;normalized[2]=0;normalized[3]=0
            let scope=if_nametoindex("en0")
            if scope>0{return (normalized,scope)}
        }
        return nil
    }
    private static func ipv6Listener(_ address:Data,_ scope:UInt32)throws->Int32 {
        let fd=Darwin.socket(AF_INET6,SOCK_STREAM,IPPROTO_TCP)
        guard fd>=0 else{throw NativePairing.error("IPv6 upload socket")}
        do {
            var one:Int32=1
            guard setsockopt(fd,SOL_SOCKET,SO_REUSEADDR,&one,socklen_t(MemoryLayout<Int32>.size))==0,
                  setsockopt(fd,IPPROTO_IPV6,IPV6_V6ONLY,&one,socklen_t(MemoryLayout<Int32>.size))==0 else{throw NativePairing.error("IPv6 upload options")}
            var a=sockaddr_in6();a.sin6_len=UInt8(MemoryLayout<sockaddr_in6>.size);a.sin6_family=sa_family_t(AF_INET6);a.sin6_port=UInt16(1005).bigEndian;a.sin6_scope_id=scope
            withUnsafeMutableBytes(of:&a.sin6_addr){address.copyBytes(to:$0)}
            let rc=withUnsafePointer(to:&a){p in p.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.bind(fd,$0,socklen_t(MemoryLayout<sockaddr_in6>.size))}}
            guard rc==0,Darwin.listen(fd,1)==0 else{throw NativePairing.error("IPv6 upload bind/listen")}
            try NativePairing.nonblocking(fd);return fd
        } catch {Darwin.close(fd);throw error}
    }
    private static func accept(_ fds:[Int32],peer:UInt32,peer6:Data?,end:Date)throws->Int32 {
        while Date()<end {
            try BlockingIO.checkCancellation()
            var pollers=fds.map{pollfd(fd:$0,events:Int16(POLLIN),revents:0)}
            let rc=pollers.withUnsafeMutableBufferPointer{Darwin.poll($0.baseAddress,nfds_t($0.count),200)}
            if rc<0 {if errno==EINTR{continue};throw NativePairing.error("Upload accept poll")}
            for p in pollers where p.revents & Int16(POLLIN) != 0 {
                var storage=sockaddr_storage(),len=socklen_t(MemoryLayout<sockaddr_storage>.size)
                let fd=withUnsafeMutablePointer(to:&storage){p0 in p0.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.accept(p.fd,$0,&len)}}
                if fd<0 {if errno==EAGAIN || errno==EWOULDBLOCK || errno==EINTR {continue};throw NativePairing.error("Upload accept")}
                var match=false
                if storage.ss_family==sa_family_t(AF_INET) {
                    match=withUnsafePointer(to:&storage){p0 in p0.withMemoryRebound(to:sockaddr_in.self,capacity:1){UInt32(bigEndian:$0.pointee.sin_addr.s_addr)==peer}}
                } else if storage.ss_family==sa_family_t(AF_INET6),let peer6 {
                    var a=withUnsafePointer(to:&storage){p0 in p0.withMemoryRebound(to:sockaddr_in6.self,capacity:1){$0.pointee}}
                    var ip=withUnsafeBytes(of:&a.sin6_addr){Data($0)}
                    if ip[0]==0xfe,ip[1]&0xc0==0x80 {ip[2]=0;ip[3]=0}
                    match=ip==peer6
                }
                if match{return fd}
                Darwin.close(fd)
            }
        }
        throw WorkerError.invalid("Timed out waiting for the selected PS5 upload connection")
    }
    private static func discovery(_ fd:Int32,peer:UInt32,local:UInt32,firmware:String,end:Date,report:@escaping @Sendable(String)async->Void)async throws {
        var announced=false
        while Date()<end {
            try Task.checkCancellation()
            guard try await NativePairing.pollInput([fd])[0] else{continue}
            var bytes=[UInt8](repeating:0,count:4096),addr=sockaddr_in(),len=socklen_t(MemoryLayout<sockaddr_in>.size)
            let n=bytes.withUnsafeMutableBytes{b in withUnsafeMutablePointer(to:&addr){p in p.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.recvfrom(fd,b.baseAddress,b.count,0,$0,&len)}}}
            guard n>0,UInt32(bigEndian:addr.sin_addr.s_addr)==peer,
                let verb=String(decoding:bytes.prefix(n),as:UTF8.self).split(separator:" ",maxSplits:1).first,
                let reply=PairingWire.reply(command:String(verb),localIP:IPv4DiscoveryScope.text(local),firmware:firmware),
                let text=String(data:reply,encoding:.utf8) else{continue}
            let data=Data(text.replacingOccurrences(of:"GarlicTransfer Pairing",with:"GarlicTransfer iOS").utf8)
            _=data.withUnsafeBytes{b in withUnsafePointer(to:&addr){p in p.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.sendto(fd,b.baseAddress,b.count,0,$0,len)}}}
            if !announced {announced=true;await report("PS5 discovery answered. Select GarlicTransfer iOS on the console.")}
        }
        throw WorkerError.invalid("Upload discovery timed out")
    }
    private static func info(_ body:Data,local:UInt32,ipv6:Data?)throws->Data {
        guard body.count==88,let hardware=DownloadWire.read32(body,44),[1,2,3].contains(hardware) else{throw WorkerError.invalid("Unsupported source power request")}
        var out=Data(repeating:0,count:72)
        out.replaceSubrange(0..<6,with:PairingWire.hexBytes(sourceID)!)
        out[6]=1
        out.replaceSubrange(8..<16,with:body[44..<52])
        out.replaceSubrange(18..<20,with:DownloadWire.le16(1))
        out.replaceSubrange(20..<37,with:body[56..<73])
        out.replaceSubrange(32..<36,with:body[76..<80])
        if hardware==3,let ipv6 {
            out.replaceSubrange(40..<44,with:body[76..<80])
            out.replaceSubrange(48..<52,with:DownloadWire.le32(1))
            out.replaceSubrange(52..<56,with:body[84..<88])
            out.replaceSubrange(56..<72,with:ipv6)
        } else {
            out.replaceSubrange(16..<18,with:DownloadWire.le16(1))
            out.replaceSubrange(40..<44,with:DownloadWire.le32(1))
            out.replaceSubrange(44..<48,with:body[84..<88])
            let mapped=PairingWire.hexBytes(String(format:"00000000000000000000ffff%08x",local))!
            out.replaceSubrange(48..<64,with:mapped)
        }
        return out
    }
    private static func command(_ fd:Int32,console:LocatedConsole,approval:Data,local:UInt32,ipv6:Data?,state:SourceState,api:WorkerClient,key:String,end:Date,report:@escaping @Sendable(String)async->Void,waitPower:@escaping @Sendable()async throws->Void)async throws {
        let r=try await SourceRecords.open(fd,command:true,api:api,key:key,state:state,report:report)
        while Date()<end {
            let h=try await SourceHeader(r.receive(end))
            await state.activity()
            await report("[Command] RX "+h.summary)
            let body=h.cmd==0x92 && h.size==4_000_000 ? Data() : try await r.body(h.size,end)
            switch h.cmd {
            case 0x91,0x93:
                guard try PairingWire.prefix(body:body,hostID:console.info.hostID)==approval else{throw WorkerError.invalid("Upload approval differs from saved pairing. Pair the selected console again.")}
                let reply=try info(body,local:local,ipv6:ipv6)
                await report("[Command] Approval matched, hardware \(DownloadWire.read32(body,44) ?? 0), advertising \(ipv6 == nil ? "IPv4" : "IPv6 available").")
                if h.cmd==0x91 {
                    try await r.response(h,33,end:end)
                    await report("PS5 requested source power confirmation. Continuing automatically in 1 second, Continue is available as a manual fallback.")
                    try await waitPower()
                    await report("[Command] Source power confirmation released.")
                }
                await state.authorize()
                try await r.response(h,0,reply,end:end)
                await report("Paired console authorized. Waiting for save requests.")
            case 0x92:
                try await r.response(h,0,body,end:end)
                await report("[Command] Echo response sent, closing echo connection.")
                return
            case 0xa1:
                try await r.response(h,end:end);try await r.send(DownloadWire.le32(1000),end)
            case 0xb3:
                guard await state.isApproved() else{throw WorkerError.invalid("End-session command before console approval")}
                try await r.response(h,end:end);await state.acknowledgeCommandEnd()
                await report("[Command] End-session acknowledgement sent.")
                return
            case 0x94,0xb0,0xb1,0xb4:
                try await r.response(h,end:end)
                if h.cmd==0x94 {await state.finishCommand()}
                await report("[Command] Response sent for "+h.summary+"; closing command connection.")
                return
            default:
                try await r.response(h,2,end:end)
                throw WorkerError.invalid("Unsupported upload command 0x"+String(h.cmd,radix:16))
            }
        }
    }
    private static func data(_ fd:Int32,snapshot:Snapshot,state:SourceState,api:WorkerClient,key:String,end:Date,report:@escaping @Sendable(String)async->Void)async throws->Bool {
        let r=try await SourceRecords.open(fd,command:false,api:api,key:key,state:state,report:report)
        var served=false
        while Date()<end {
            let h=try await SourceHeader(r.receive(end,idleTimeout:served ? 60 : nil))
            await state.activity()
            await report("[Data] RX "+h.summary)
            if h.cmd==0x92 {
                try await r.response(h,declared:h.size,end:end)
                var left=h.size
                while left>0 {
                    let chunk:Data
                    do {chunk=try await r.receive(end,idleTimeout:60)}
                    catch let closed as NativePairing.SocketClosed {throw NativePairing.SocketClosed(detail:closed.detail)}
                    guard !chunk.isEmpty,chunk.count<=left else{throw WorkerError.invalid("Invalid upload echo")}
                    try await r.send(chunk,end);left-=chunk.count
                }
                await report("[Data] Echo completed.")
                return false
            }
            let body=try await r.body(h.size,end)
            guard await state.isApproved() else{throw WorkerError.invalid("Source data request preceded console approval")}
            switch h.cmd {
            case 0xa0:
                for i in 0...6 {try await r.response(h,i<6 ? 0x23 : 0,end:end)}
                await report("[Data] Preparation responses sent.")
            case 0xb2:
                guard body.count>=8,let type=DownloadWire.read32(body,0),let id=DownloadWire.read32(body,4) else{throw WorkerError.invalid("Malformed upload file request")}
                await report("[Data] File request type=\(type) entry=\(id).")
                if type==1 {
                    try await r.response(h,0,snapshot.metadata,end:end)
                    await report("Sent prepared save catalogue.")
                } else if [2,3].contains(type),id==snapshot.entry {
                    if type==2 {
                        guard await state.beginPayload() else{throw WorkerError.invalid("Repeated image-transfer request refused. Verify console saves before starting a new upload.")}
                    }
                    try await r.response(h,end:end)
                    var count:UInt64=0
                    for item in snapshot.manifest.files {
                        guard let header=PairingWire.hexBytes(item.header) else{throw WorkerError.invalid("Missing prepared transfer record")}
                        // The app owns this immutable prepared file. Verify
                        // it before sending and stream the same open handle.
                        let input=try FileHandle(forReadingFrom:snapshot.folder.appendingPathComponent(item.file))
                        defer{try? input.close()}
                        let recordBytes=0x200000
                        let verified=try await BlockingIO.run {
                            var hashes:[Data]=[]
                            _=try DiskSaveIO.verifyDownloadedCopy(input,size:item.size,sha256:item.sha256,blockBytes:recordBytes){hashes.append(Data(SHA256.hash(data:$0)))}
                            return hashes
                        }
                        try input.seek(toOffset:0)
                        await report("[Data] Sending file record — \(item.file), \(item.size) bytes, checksum verified.")
                        try await r.send(header,end)
                        if type==2 {
                            var remaining=Int(item.size)
                            for hash in verified {
                                try Task.checkCancellation()
                                let n=min(recordBytes,remaining)
                                guard let chunk=try input.read(upToCount:n),chunk.count==n,Data(SHA256.hash(data:chunk))==hash else {
                                    throw WorkerError.invalid("Prepared image changed during upload.")
                                }
                                try await r.send(chunk,end);remaining-=n;count+=UInt64(n)
                            }
                            await state.imageSent(item.size)
                            await report("Sent \(count/1048576) of \(snapshot.bytes/1048576) MiB — \(item.file)")
                        }
                    }
                    guard let final=PairingWire.hexBytes(snapshot.manifest.final_header) else{throw WorkerError.invalid("Missing original transfer end record")}
                    try await r.send(final,end)
                    if type==2 {
                        served=true
                        await state.markFinalSent()
                        await report("All prepared images and original end-of-files record sent. Waiting for console transfer completion.")
                    }
                } else {
                    try await r.response(h,end:end);try await r.send(UploadWire.final(entry:id),end)
                    await report("[Data] No prepared payload for requested entry/type, final record sent.")
                }
            case 0xb4:
                guard body.count>=16,let id=DownloadWire.read32(body,0),let n=PairingWire.read64(body,8),n<=0x200000 else{throw WorkerError.invalid("Invalid registry request")}
                try await r.response(h,end:end)
                try await r.send(DownloadWire.le32(0x35505247)+Data(body.prefix(4))+PairingWire.le64(UInt64(body[4]))+Data(body[8..<16]),end)
                try await r.send(id==0x02020000 ? DownloadWire.le32(1) : Data(repeating:0,count:Int(n)),end)
                await report("[Data] Global registry response key=0x"+String(id,radix:16)+" requested bytes=\(n).")
            case 0xb5:
                guard body.count>=24,let uid=DownloadWire.read32(body,0),let id=DownloadWire.read32(body,4),let type=DownloadWire.read32(body,8),let n=PairingWire.read64(body,16),n<=0x200000 else{throw WorkerError.invalid("Invalid user registry request")}
                var value=Data(repeating:0,count:Int(n))
                var origin="unavailable"
                if uid==snapshot.userID,type==1 {
                    let captured:Data?
                    if id==0x101,!snapshot.login.isEmpty {captured=Data((snapshot.login+"\0").utf8);origin="original catalogue"}
                    else if id==0x8c0,let region=snapshot.region {captured=region;origin="original console registry"}
                    else {captured=nil}
                    if let captured {
                        let size=min(captured.count,value.count)
                        value.replaceSubrange(0..<size,with:captured.prefix(size))
                    }
                }
                try await r.response(h,end:end)
                try await r.send(DownloadWire.le32(0x35525547)+Data(body.prefix(12))+Data(body[16..<24]),end)
                try await r.send(value,end)
                await report("[Data] User registry response key=0x"+String(id,radix:16)+" type=\(type) bytes=\(n), matched user=\(uid==snapshot.userID), source=\(origin).")
            case 0xb1:try await r.response(h,end:end)
            case 0xb3:
                try await r.response(h,end:end)
                if served {await state.finishData();return true}
                throw WorkerError.invalid("PS5 ended the session without requesting save images. It may already have this save. Back up and check the destination before retrying.")
            default:throw WorkerError.invalid("Unsupported upload data command 0x"+String(h.cmd,radix:16))
            }
        }
        throw WorkerError.invalid("Upload data session timed out")
    }
    static func run(package:PreparedUpload,console:LocatedConsole,approval:Data,api:WorkerClient,key:String,report:@escaping @Sendable(String)async->Void,waitPower:@escaping @Sendable()async throws->Void)async throws {
        await report("[Preflight] Checking \(package.count) images, \(package.bytes) bytes, catalogue and hashes.")
        let snap=try await BlockingIO.run {try snapshot(package)}
        await report("[Preflight] Prepared payload integrity verified. Original catalogue entry preserved, login \(snap.login.isEmpty ? "missing" : "present"), account region \(snap.region == nil ? "missing" : "captured").")
        let (local,mask)=try LANDiscovery.wifi()
        guard let peer=IPv4DiscoveryScope.parse(console.ip),IPv4DiscoveryScope.allowed(peer,local:local,mask:mask) else{throw WorkerError.invalid("Selected PS5 is not on the current Wi-Fi network")}
        let fresh=try await LANDiscovery.scanAsync(manualIP:console.ip,cachedIP:nil)
        guard fresh.count==1,let found=fresh.first,found.info.hostID.lowercased()==console.info.hostID.lowercased(),found.info.firmware==console.info.firmware else{throw WorkerError.invalid("Selected console identity changed. Locate it again.")}
        await report("[Network] Selected console verified, firmware \(found.info.firmware).")
        let peer6=try? await NativeDownload.sourcePeerIPv6(peer:peer,local:local)
        try Task.checkCancellation()
        await report("[Network] Peer link-local IPv6 \(peer6 == nil ? "not verified" : "verified").")
        var local6:Data?,data6:Int32?
        if peer6 != nil,let (address,scope)=localIPv6() {
            data6=try ipv6Listener(address,scope);local6=address
        }
        defer{if let data6{Darwin.close(data6)}}
        let udp=try listener(local,1006,udp:true);defer{Darwin.close(udp)}
        await report("[Network] UDP discovery port 1006 bound.")
        let cmd=try listener(local,1004);defer{Darwin.close(cmd)}
        await report("[Network] TCP command port 1004 listening.")
        let payload=try listener(local,1005);defer{Darwin.close(payload)}
        await report("[Network] TCP data port 1005 listening.")
        let fds=[payload]+(data6.map{[$0]} ?? [])
        let advertised=local6
        let approvalTimeout:TimeInterval=900
        let approvalEnd=ProcessInfo.processInfo.systemUptime+approvalTimeout
        // Upstream PR #85 removes the overall upload deadline. Keep approval,
        // handshake, inactivity and completion safeguards independent of elapsed time.
        let end=Date.distantFuture,state=SourceState()
        await report("Source listening. On PS5 open Settings > System > System Software > Data Transfer, then select GarlicTransfer iOS. "+(advertised != nil ? "IPv4 and verified IPv6 ready." : "IPv4 only, some firmware may require IPv6."))
        try await withThrowingTaskGroup(of:Int.self){group in
            group.addTask {
                while !(await state.hasStartedPayload()) {
                    guard ProcessInfo.processInfo.systemUptime<approvalEnd else {
                        throw WorkerError.invalid("Timed out waiting for the PS5 to request save images.")
                    }
                    try await Task.sleep(for:.seconds(1))
                    switch await state.idleDecision() {
                    case .none:break
                    case .warn:await report("PS5 has not answered for a minute. Check its Data Transfer screen or cancel.")
                    case .stop:throw WorkerError.invalid("PS5 stopped answering before any save images were sent. Check the console before retrying.")
                    }
                }
                return 0
            }
            group.addTask {try await discovery(udp,peer:peer,local:local,firmware:console.info.firmware,end:end,report:report);return 0}
            group.addTask {
                var disconnects=0
                while Date()<end {
                    if await state.payloadComplete() {return 1}
                    let fd=try await BlockingIO.run {try accept([cmd],peer:peer,peer6:nil,end:end)}
                    await state.activity()
                    do {
                        defer{Darwin.close(fd)}
                        try await command(fd,console:console,approval:approval,local:local,ipv6:advertised,state:state,api:api,key:key,end:end,report:report,waitPower:waitPower)
                        await report("[Command] Connection closed.")
                    } catch let closed as NativePairing.SocketClosed {
                        // Desktop source keeps listening when an independent
                        // command socket closes. Never replay a request.
                        disconnects+=1
                        if await state.hasStartedPayload() {
                            await report("[Command] Connection closed during data transfer, leaving the existing data channel running. "+closed.localizedDescription)
                            await state.finishCommand()
                            return 1
                        }
                        guard disconnects<=5 else{throw closed}
                        await report("[Command] "+closed.localizedDescription+", listening for a fresh console connection (\(disconnects)/5).")
                    } catch {
                        if !(error is CancellationError) {await report("[Command] ERROR: "+error.localizedDescription)}
                        throw error
                    }
                    if await state.done() {return 1}
                    if await state.hasCommandEndAcknowledgement(){return 1}
                }
                return 1
            }
            group.addTask {
                var disconnects=0
                while Date()<end {
                    let fd=try await BlockingIO.run {try accept(fds,peer:peer,peer6:peer6,end:end)}
                    await state.activity()
                    do {
                        defer{Darwin.close(fd)}
                        if try await data(fd,snapshot:snap,state:state,api:api,key:key,end:end,report:report){return 2}
                    } catch let closed as NativePairing.SocketClosed {
                        disconnects+=1
                        if await state.hasStartedPayload() {
                            let (images,bytes,final)=await state.progress()
                            if final && images==snap.manifest.files.count && bytes==snap.bytes {
                                await report("[Data] All \(images) images (\(bytes) bytes) and end record sent, console closed before data acknowledgement. Waiting briefly for control channel.")
                                // Only a clean header-boundary EOF can be the
                                // normal shutdown observed on real hardware.
                                return closed.kind.isCleanHeaderEOF(readingHeader:true) ? 3 : 4
                            }
                            throw WorkerError.invalid("Transfer interrupted after \(images)/\(snap.manifest.files.count) complete images (\(bytes) bytes), end record sent=\(final). Check the PS5 before retrying. "+closed.localizedDescription)
                        }
                        guard disconnects<=5 else{throw closed}
                        await report("[Data] "+closed.localizedDescription+", waiting for a fresh connection (\(disconnects)/5).")
                    } catch {
                        if !(error is CancellationError) {await report("[Data] ERROR: "+error.localizedDescription)}
                        throw error
                    }
                }
                throw WorkerError.invalid("No completed upload data session")
            }
            while let result=try await group.next() {
                if result==2 || result==3 || result==4 {
                    // A command B3 acknowledgement plus a clean data EOF
                    // is the observed normal shutdown on the PS5 Pro.
                    // Bare EOF, 0x94, and transport errors are not success.
                    var outcome=await state.completion(expectedImages:snap.manifest.files.count,expectedBytes:snap.bytes,cleanDataEOF:result==3)
                    if outcome == .unacknowledged && result==3 {
                        for _ in 0..<100 {
                            try await Task.sleep(for:.milliseconds(200))
                            outcome=await state.completion(expectedImages:snap.manifest.files.count,expectedBytes:snap.bytes,cleanDataEOF:true)
                            if outcome != .unacknowledged {break}
                        }
                    }
                    try Task.checkCancellation()
                    group.cancelAll()
                    switch outcome {
                    case .acknowledged:
                        await report("Transfer complete — \(snap.manifest.files.count)/\(snap.manifest.files.count) save images sent and PS5 end-session acknowledged. Verify saves in-game.")
                        return
                    case .unacknowledged:
                        throw WorkerError.invalid("All images and the original end-of-files record were sent, but the PS5 did not acknowledge completion. Check the console before retrying.")
                    case .interrupted:
                        throw WorkerError.invalid("Transfer incomplete. Check the console before retrying.")
                    }
                }
            }
            throw WorkerError.invalid("Upload ended without data-session acknowledgement")
        }
    }
}
