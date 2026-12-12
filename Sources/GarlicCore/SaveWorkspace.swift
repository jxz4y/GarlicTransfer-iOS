import Foundation

/// Bounded, read-only snapshots of editable PS5 workspaces. Never follow
/// symlinks, silently omit save files, or combine independent save roots.
public enum SaveWorkspace {
    private static let keys:Set<URLResourceKey> = [.isDirectoryKey,.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]
    private static func kind(_ url:URL)throws->URLResourceValues {
        let v=try url.resourceValues(forKeys:keys)
        guard v.isSymbolicLink != true, v.isDirectory==true || v.isRegularFile==true else {
            throw WorkerError.invalid("Workspace contains a symbolic link or unsupported file")
        }
        return v
    }
    private static func files(_ root:URL,limit:Int)throws->[URL] {
        guard try kind(root).isDirectory==true else{throw WorkerError.invalid("Choose a workspace folder")}
        let fm=FileManager.default
        var pending=[root],result:[URL]=[],count=0,total=0
        while let dir=pending.popLast() {
            try Task.checkCancellation()
            for url in try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:Array(keys)) {
                try Task.checkCancellation()
                count+=1
                guard count<10000 else{throw WorkerError.invalid("Workspace has too many entries")}
                let v=try kind(url)
                if v.isDirectory==true {pending.append(url)}
                else {
                    guard let size=v.fileSize,size>=0,size<=limit-total else{throw WorkerError.invalid("Workspace exceeds the size limit")}
                    total+=size
                    result.append(url)
                }
            }
        }
        return result.sorted{$0.path<$1.path}
    }
    private static func path(_ file:URL,under root:URL)throws->String {
        let prefix=root.standardizedFileURL.path.hasSuffix("/") ? root.standardizedFileURL.path : root.standardizedFileURL.path+"/"
        let p=file.standardizedFileURL.path
        guard p.hasPrefix(prefix) else{throw WorkerError.invalid("File is outside workspace")}
        return String(p.dropFirst(prefix.count))
    }
    public static func roots(_ root:URL)throws->[URL] {
        let entries=try files(root,limit:512*1024*1024)
        let names=Set(entries.map{$0.standardizedFileURL.path})
        let roots=entries.filter{$0.lastPathComponent=="param.sfo" && $0.deletingLastPathComponent().lastPathComponent=="sce_sys"}.map{$0.deletingLastPathComponent().deletingLastPathComponent()}.filter {
            names.contains($0.appendingPathComponent("chives.json").standardizedFileURL.path) &&
            names.contains($0.appendingPathComponent("sce_sys/keystone").standardizedFileURL.path)
        }.sorted{$0.path<$1.path}
        guard !roots.isEmpty else{throw WorkerError.invalid("No complete PS5 saves found (chives.json, sce_sys/param.sfo and keystone are required)")}
        for r in roots {
            guard !roots.contains(where:{$0 != r && r.standardizedFileURL.path.hasPrefix($0.standardizedFileURL.path+"/")}) else{throw WorkerError.invalid("Nested save roots are ambiguous")}
        }
        return roots
    }
    /// Extract an independent test copy of a single complete decrypted save.
    /// Normalize the folder root without modifying the source ZIP. Destination
    /// must not already exist; partial extractions are never published.
    public static func extractSingleFolder(from source:URL,to destination:URL)throws {
        let fm=FileManager.default
        guard !fm.fileExists(atPath:destination.path) else{throw WorkerError.invalid("Test save folder already exists")}
        let staging=destination.deletingLastPathComponent().appendingPathComponent("extract-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:staging,withIntermediateDirectories:false)
        defer{try? fm.removeItem(at:staging)}
        try SaveOwner.extractArchive(at:source,to:staging)
        let found=try roots(staging)
        guard found.count==1,let root=found.first else{throw WorkerError.invalid("Expected one complete decrypted save")}
        try Task.checkCancellation()
        // Refuse unexpected files outside the selected save root instead of
        // silently discarding data from an unusual worker response.
        let prefix=root.standardizedFileURL.path+"/"
        guard try files(staging,limit:512*1024*1024).allSatisfy({$0.standardizedFileURL.path.hasPrefix(prefix)}) else {
            throw WorkerError.invalid("Unexpected files outside the decrypted save")
        }
        try fm.moveItem(at:root,to:destination)
    }
    /// Export exactly the selected editable save roots, not their shared parent.
    public static func archiveSelected(_ workspaces:[(id:UUID,url:URL)],to destination:URL,limit:Int=WorkerClient.maxInput)throws {
        guard !workspaces.isEmpty,Set(workspaces.map(\.id)).count==workspaces.count else{throw WorkerError.invalid("Invalid workspace selection")}
        var entries:[(name:String,url:URL)]=[]
        var used=Set<String>()
        for workspace in workspaces {
            try Task.checkCancellation()
            let found=try roots(workspace.url)
            guard found.count==1,let root=found.first else{throw WorkerError.invalid("Expected one complete save per selected workspace")}
            let metadata=root.appendingPathComponent("chives.json")
            let size=try metadata.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
            let geometry=size>0 && size<=1024*1024 ? try? JSONDecoder().decode(EncryptionGeometry.self,from:Data(contentsOf:metadata)) : nil
            let original=geometry?.encrypted_name ?? workspace.url.lastPathComponent
            let stripped=original.hasPrefix("sdimg_") ? String(original.dropFirst(6)) : original
            let forbidden=CharacterSet(charactersIn:"/\\:*?\"<>|").union(.controlCharacters)
            let cleaned=String(stripped.components(separatedBy:forbidden).joined(separator:"_").trimmingCharacters(in:CharacterSet(charactersIn:" .")).prefix(72))
            let base=cleaned.isEmpty ? "Save" : cleaned
            var name=base,index=2
            while !used.insert(name.lowercased()).inserted {
                name=base+" ("+String(index)+")"
                index+=1
            }
            for file in try files(root,limit:limit) {
                entries.append((name:name+"/"+(try path(file,under:root)),url:file))
                guard entries.count<10000 else{throw WorkerError.invalid("Workspace has too many entries")}
            }
        }
        try DiskSaveIO.storedZIP(entries,to:destination,limit:limit)
    }
    /// Metadata from the original encrypted container, not a user-controlled folder label.
    public struct EncryptionBatchImage:Codable,Sendable,Equatable {
        public let name:String
        public let size:Int
        public init(name:String,size:Int) {self.name=name;self.size=size}
    }
    private struct EncryptionGeometry:Decodable {
        let schema_version:Int
        let platform:String
        let encrypted_name:String
        let original_image_size_bytes:Int
    }
    /// Build a single archive with one top-level folder per independently
    /// decrypted save, using the same folder layout as the hosted service.
    /// Only combine saves with known distinct names, matching title, and
    /// bounded combined input and expected output sizes.
    public static func prepareEncryptionBatch(_ candidates:[(id:UUID,url:URL)],in staging:URL,to destination:URL,limit:Int)throws->[UUID:EncryptionBatchImage] {
        let cap=min(limit,BatchDecryptPolicy.maxBytes)
        guard candidates.count>1,cap>4096 else{return [:]}
        var expected:[UUID:EncryptionBatchImage]=[:]
        var entries:[(name:String,url:URL)]=[]
        var title:String?,names=Set<String>(),inputBytes=0,outputBytes=0
        for (index,candidate) in candidates.prefix(EncryptionQueueGrouping.maxCount).enumerated() {
            try Task.checkCancellation()
            let root=staging.appendingPathComponent(candidate.id.uuidString,isDirectory:true)
            do {
                try extractSingleFolder(from:candidate.url,to:root)
                let sidecar=root.appendingPathComponent("chives.json")
                let sfo=root.appendingPathComponent("sce_sys/param.sfo")
                let sidecarSize=try sidecar.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
                let sfoSize=try sfo.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
                guard sidecarSize>0,sidecarSize<=1024*1024,sfoSize>0,sfoSize<=32768 else{throw WorkerError.invalid("Missing batch metadata.")}
                let geometry=try JSONDecoder().decode(EncryptionGeometry.self,from:Data(contentsOf:sidecar))
                let (_,game)=try SaveOwner.patchRegionSFO(Data(contentsOf:sfo),target:"PPSA00000")
                let name=geometry.encrypted_name,size=geometry.original_image_size_bytes
                guard geometry.schema_version==1,geometry.platform=="PS5",
                      BatchDecryptPolicy.safeName(name),size>4096,size<=cap-outputBytes-1024,
                      title==nil || title==game,!names.contains(name.lowercased()) else{throw WorkerError.invalid("Incompatible encryption batch metadata.")}
                var additions:[(name:String,url:URL)]=[]
                var cost=0
                for file in try files(root,limit:cap) {
                    let relative=name+"/"+(try path(file,under:root))
                    let length=try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
                    let overhead=128+relative.utf8.count*2
                    guard length>=0,overhead<=cap-inputBytes-cost,length<=cap-inputBytes-cost-overhead else{throw WorkerError.invalid("Encryption batch input limit reached.")}
                    cost+=length+overhead
                    additions.append((name:relative,url:file))
                }
                guard !additions.isEmpty,entries.count+additions.count<10000 else{throw WorkerError.invalid("Invalid encryption batch files.")}
                title=game;names.insert(name.lowercased())
                inputBytes+=cost;outputBytes+=size+1024
                entries.append(contentsOf:additions)
                expected[candidate.id]=EncryptionBatchImage(name:name,size:size)
            } catch {
                try Task.checkCancellation()
                // An unsupported leader must use the normal single-save path;
                // incompatible peers remain pending rather than being discarded.
                if index==0 {return [:]}
            }
        }
        guard expected.count>1 else{return [:]}
        try DiskSaveIO.storedZIP(entries,to:destination,limit:cap)
        return expected
    }
    public static func archive(_ root:URL,to destination:URL,limit:Int=WorkerClient.maxInput,single:Bool=true)throws {
        let found=try roots(root)
        guard !single || found.count==1 else{throw WorkerError.invalid("Select one save slot or use batch workspace import")}
        let base=single ? found[0] : root
        let entries=try files(base,limit:limit).map{(name:try path($0,under:base),url:$0)}
        try DiskSaveIO.storedZIP(entries,to:destination,limit:limit)
        do {
            if single,try SaveOwner.fromZIP(at:destination)==nil {throw WorkerError.invalid("Invalid decrypted save metadata.")}
        } catch {try? FileManager.default.removeItem(at:destination);throw error}
    }
    public static func archive(_ root:URL,limit:Int=WorkerClient.maxInput,single:Bool=true)throws->Data {
        let base:URL
        if single {
            let found=try roots(root)
            guard found.count==1,let first=found.first else{throw WorkerError.invalid("Select one save slot or use batch workspace import")}
            base=first
        } else { _=try roots(root);base=root }
        let memoryLimit=SaveInputBudget.currentBufferedLimit(ceiling:limit)
        var entries:[SaveOwner.HandoffEntry]=[],total=0
        for url in try files(base,limit:memoryLimit) {
            try Task.checkCancellation()
            let name=try path(url,under:base)
            let v=try kind(url)
            guard let size=v.fileSize,size<=limit-total else{throw WorkerError.invalid("Workspace changed or exceeds size limit")}
            let data=try Data(contentsOf:url,options:.mappedIfSafe)
            guard data.count==size else{throw WorkerError.invalid("Workspace file changed while reading")}
            total+=size
            entries.append(.init(name:name,bytes:Data(data)))
        }
        let archive=try SaveOwner.storedZIP(entries,limit:memoryLimit)
        if single {try SaveOwner.validateEncryptArchive(archive)}
        return archive
    }
}
