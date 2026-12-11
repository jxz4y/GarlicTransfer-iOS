import Foundation
import GarlicCore

// Only public copies live in Documents. Queue/checkpoints, approval and
// credentials remain in Application Support/Keychain. A private receipt
// prevents recreating a copy that the user moved or deleted in Files.
actor PublicSaveLibrary {
    private let fm=FileManager.default
    private var documents:URL {fm.urls(for:.documentDirectory,in:.userDomainMask)[0]}
    private let privateRoot:URL
    init(privateRoot:URL) {self.privateRoot=privateRoot}
    private var receipts:URL {privateRoot.appendingPathComponent("FilePublications",isDirectory:true)}
    private var staging:URL {privateRoot.appendingPathComponent("FilePublicationStaging",isDirectory:true)}
    private func mkdir(_ url:URL)throws {
        try fm.createDirectory(at:url,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.complete])
    }
    func initialize()throws {
        for folder in ["Downloads","Decrypted","Encrypted","Resigned","Imports","Exports"] {
            try mkdir(documents.appendingPathComponent(folder,isDirectory:true))
        }
        try mkdir(receipts);try mkdir(staging)
    }
    private func clean(_ input:String)->String {
        let forbidden=CharacterSet(charactersIn:"/\\:\0").union(.controlCharacters)
        let value=input.components(separatedBy:forbidden).joined(separator:"_").trimmingCharacters(in:.whitespacesAndNewlines)
        let name=String(value.prefix(72))
        return name.isEmpty || name=="." || name==".." ? "Save" : name
    }
    private func receipt(_ id:UUID,_ kind:String)->URL {receipts.appendingPathComponent(kind+"-"+id.uuidString)}
    private func alreadyPublished(_ id:UUID,_ kind:String)->Bool {fm.fileExists(atPath:receipt(id,kind).path)}
    private func mark(_ id:UUID,_ kind:String)throws {
        try Data("published".utf8).write(to:receipt(id,kind),options:[.atomic,.completeFileProtection])
    }
    // Record actual published paths, including collision-generated names.
    private func locationReceipt(_ id:UUID,_ kind:String)->URL {receipt(id,"location-"+kind)}
    private func rememberLocation(_ id:UUID,_ kind:String,_ url:URL)throws {
        let base=documents.standardizedFileURL.pathComponents
        let full=url.standardizedFileURL.pathComponents
        guard full.starts(with:base),full.count>base.count else{throw WorkerError.invalid("Invalid publication location")}
        try JSONEncoder().encode(Array(full.dropFirst(base.count))).write(to:locationReceipt(id,kind),options:[.atomic,.completeFileProtection])
    }
    private func existingPath(_ parts:[String],category:String,directory:Bool)throws->URL? {
        guard parts.count>=2,parts.first==category,parts.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\\")
        }) else{throw WorkerError.invalid("Invalid public save location")}
        var current=documents
        for (index,part) in parts.enumerated() {
            current=current.appendingPathComponent(part)
            if !fm.fileExists(atPath:current.path) {return nil}
            let values=try current.resourceValues(forKeys:[.isDirectoryKey,.isRegularFileKey,.isSymbolicLinkKey])
            let needsDirectory=index<parts.count-1 || directory
            guard values.isSymbolicLink != true,needsDirectory ? values.isDirectory==true : values.isRegularFile==true else {
                throw WorkerError.invalid("Public save path is not a regular file or folder")
            }
        }
        return current
    }
    private func removePublished(_ url:URL,category:String)throws {
        try fm.removeItem(at:url)
        let root=documents.appendingPathComponent(category).standardizedFileURL.path
        var parent=url.deletingLastPathComponent()
        while parent.standardizedFileURL.path.hasPrefix(root+"/") {
            guard (try? fm.contentsOfDirectory(atPath:parent.path).isEmpty)==true else{break}
            try fm.removeItem(at:parent)
            parent=parent.deletingLastPathComponent()
        }
    }
    private func deleteRecorded(_ id:UUID,kind:String,category:String,directory:Bool)throws->Bool {
        let record=locationReceipt(id,kind)
        guard fm.fileExists(atPath:record.path) else{return false}
        let parts=try JSONDecoder().decode([String].self,from:Data(contentsOf:record))
        if let url=try existingPath(parts,category:category,directory:directory) {try removePublished(url,category:category)}
        // Keep the receipt as a tombstone so a failed checkpoint write cannot
        // cause the deleted public copy to be republished.
        return true
    }
    private func matchingNames(in parent:URL,name:String)throws->[String] {
        guard fm.fileExists(atPath:parent.path) else{return []}
        return try fm.contentsOfDirectory(atPath:parent.path).filter {value in
            value==name || (value.hasSuffix("-"+name) && value.count==37+name.count && UUID(uuidString:String(value.prefix(36))) != nil)
        }
    }
    func deleteDownload(id:UUID,source:URL,filename:String,game:String,titleID:String,owner:String,batch:String)throws {
        if try deleteRecorded(id,kind:"download",category:"Downloads",directory:false) {return}
        guard alreadyPublished(id,"download") else{return}
        // Legacy receipts only said "published". Resolve the exact batch and
        // compare the bytes before deleting an old collision-prone filename.
        guard UUID(uuidString:batch) != nil else{throw WorkerError.invalid("Invalid download batch")}
        let root=documents.appendingPathComponent("Downloads",isDirectory:true)
        guard fm.fileExists(atPath:root.path) else{return}
        let rootValues=try root.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard rootValues.isDirectory==true,rootValues.isSymbolicLink != true else{throw WorkerError.invalid("Invalid public downloads folder")}
        // A catalogue update may have changed the game's display name. The
        // title ID, owner and original batch UUID remain stable.
        let suffix=" - "+clean(titleID)
        let groups=try fm.contentsOfDirectory(atPath:root.path).filter{$0.hasSuffix(suffix)}
        var candidates:[URL]=[]
        for group in groups {
            let parts=["Downloads",group,clean(owner),clean(batch)]
            guard let parent=try existingPath(parts,category:"Downloads",directory:true) else{continue}
            for name in try matchingNames(in:parent,name:clean(filename)) {
                if let url=try existingPath(parts+[name],category:"Downloads",directory:false) {candidates.append(url)}
            }
        }
        let matches=candidates.filter{fm.contentsEqual(atPath:$0.path,andPath:source.path)}
        guard matches.count<=1 else{throw WorkerError.invalid("Multiple matching public downloads. Remove the ambiguous copies in Files first.")}
        if let match=matches.first {try rememberLocation(id,"download",match);try removePublished(match,category:"Downloads")}
        else if !candidates.isEmpty {throw WorkerError.invalid("The older public download has changed. Remove its copy in Files first.")}
    }
    func deleteResult(id:UUID,operation:String,label:String,gameGroup:String?)throws {
        let category:String
        switch operation {
        case "decrypt":category="Decrypted"
        case "encrypt":category="Encrypted"
        case "resign":category="Resigned"
        default:return
        }
        if operation=="decrypt",alreadyPublished(id,"workspace") {
            let parts=try JSONDecoder().decode([String].self,from:Data(contentsOf:workspaceReceipt(id)))
            guard parts.count==2 else{throw WorkerError.invalid("Invalid workspace location")}
            if let url=try existingPath(["Decrypted"]+parts,category:"Decrypted",directory:true) {try removePublished(url,category:"Decrypted")}
            // A migrated legacy wrapper can contain independent user edits.
            // Do not delete it after the tracked workspace has been removed.
            return
        }
        if try deleteRecorded(id,kind:"result",category:category,directory:true) {return}
        guard alreadyPublished(id,"result") else{return}
        let name=clean(label)+" - "+String(id.uuidString.prefix(8))
        var parents=[[category]]
        if operation=="decrypt",let gameGroup {parents.append([category,clean(gameGroup)])}
        var matches:[URL]=[]
        for parts in parents {
            let parent:URL?
            if parts.count==1 {
                let root=documents.appendingPathComponent(category)
                if fm.fileExists(atPath:root.path) {
                    let values=try root.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
                    guard values.isDirectory==true,values.isSymbolicLink != true else{throw WorkerError.invalid("Invalid public save folder")}
                    parent=root
                } else {parent=nil}
            } else {parent=try existingPath(parts,category:category,directory:true)}
            guard let parent else{continue}
            for candidate in try matchingNames(in:parent,name:name) {
                if let url=try existingPath(parts+[candidate],category:category,directory:true) {matches.append(url)}
            }
        }
        guard matches.count<=1 else{throw WorkerError.invalid("Multiple matching public results. Remove the ambiguous copies in Files first.")}
        if let match=matches.first {try rememberLocation(id,"result",match);try removePublished(match,category:category)}
    }
    private func unique(_ directory:URL,_ name:String)->URL {
        let candidate=directory.appendingPathComponent(name)
        if !fm.fileExists(atPath:candidate.path) {return candidate}
        return directory.appendingPathComponent(UUID().uuidString+"-"+name)
    }
    private func copyProtected(_ source:URL,to dest:URL)throws {
        let values=try source.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
        guard values.isRegularFile==true,values.isSymbolicLink != true else {throw WorkerError.invalid("Publication source is not a regular file")}
        try fm.copyItem(at:source,to:dest)
        try fm.setAttributes([.protectionKey:FileProtectionType.complete],ofItemAtPath:dest.path)
    }
    func publishDownload(id:UUID,source:URL,filename:String,game:String,titleID:String,owner:String,batch:String)throws {
        try initialize()
        guard !alreadyPublished(id,"download") else{return}
        let group=documents.appendingPathComponent("Downloads",isDirectory:true)
            .appendingPathComponent(clean(game)+" - "+clean(titleID),isDirectory:true)
            .appendingPathComponent(clean(owner),isDirectory:true)
            .appendingPathComponent(clean(batch),isDirectory:true)
        try mkdir(group)
        let temp=staging.appendingPathComponent(UUID().uuidString)
        defer{try? fm.removeItem(at:temp)}
        try copyProtected(source,to:temp)
        let destination=unique(group,clean(filename))
        try fm.moveItem(at:temp,to:destination)
        do {
            try rememberLocation(id,"download",destination)
            try mark(id,"download")
        } catch {
            try? fm.removeItem(at:destination)
            try? fm.removeItem(at:locationReceipt(id,"download"))
            throw error
        }
    }
    // Never follow a user-created symbolic link in the public library.
    private func ensureGroup(_ group:URL)throws {
        if fm.fileExists(atPath:group.path) {
            let values=try group.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            guard values.isDirectory==true,values.isSymbolicLink != true else {
                throw WorkerError.invalid("The public save group is not a regular directory")
            }
        } else {try mkdir(group)}
    }
    // Migrate only the original, still-present public copy. A separate
    // receipt makes this a one-time change, so subsequent user moves or
    // deletions in Files are respected. Private job files are never moved.
    private func groupExisting(id:UUID,parent:URL,group:URL,oldName:String)throws {
        guard !alreadyPublished(id,"grouped-result") else{return}
        let old=parent.appendingPathComponent(oldName,isDirectory:true)
        if fm.fileExists(atPath:old.path) {
            let values=try old.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            if values.isDirectory==true,values.isSymbolicLink != true {
                try ensureGroup(group)
                let destination=unique(group,oldName)
                try fm.moveItem(at:old,to:destination)
                do {try rememberLocation(id,"result",destination)}
                catch {try? fm.moveItem(at:destination,to:old);throw error}
            }
        }
        try mark(id,"grouped-result")
    }
    private func workspaceReceipt(_ id:UUID)->URL {receipt(id,"workspace")}
    func workspaceURL(_ id:UUID)throws->URL {
        let data=try Data(contentsOf:workspaceReceipt(id))
        guard let parts=try? JSONDecoder().decode([String].self,from:data),parts.count==2,
            parts.allSatisfy({!$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/")}) else {
            throw WorkerError.invalid("Workspace location is invalid")
        }
        var url=documents.appendingPathComponent("Decrypted",isDirectory:true)
        for part in parts {
            url=url.appendingPathComponent(part,isDirectory:true)
            let v=try url.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            guard v.isDirectory==true,v.isSymbolicLink != true else{throw WorkerError.invalid("Workspace moved or unavailable, import its current folder instead")}
        }
        return url
    }
    func gameWorkspace(ids:[UUID])throws->URL {
        guard !ids.isEmpty else{throw WorkerError.invalid("No decrypted saves available")}
        var group:URL?
        for id in ids {
            let folder=try workspaceURL(id).deletingLastPathComponent()
            if let group,group != folder {throw WorkerError.invalid("Workspace locations differ, choose the game folder in Files")}
            group=folder
        }
        guard let group else{throw WorkerError.invalid("Workspace unavailable")}
        return group
    }
    func writeWorkspaceExport(_ source:URL,name:String)throws->URL {
        let folder=documents.appendingPathComponent("Exports",isDirectory:true)
        try ensureGroup(folder)
        let base=clean(name)
        var target=folder.appendingPathComponent(base+".zip")
        var index=2
        while fm.fileExists(atPath:target.path) {
            target=folder.appendingPathComponent(base+" ("+String(index)+").zip")
            index+=1
        }
        try copyProtected(source,to:target)
        return target
    }
    func workspaceArchive(_ id:UUID,limit:Int=WorkerClient.maxInput)throws->Data {
        try SaveWorkspace.archive(workspaceURL(id),limit:limit)
    }
    func publishWorkspace(id:UUID,source:URL,label:String,gameGroup:String,slot:String)throws {
        try initialize()
        guard !alreadyPublished(id,"workspace") else{return}
        let root=documents.appendingPathComponent("Decrypted",isDirectory:true)
        let game=root.appendingPathComponent(clean(gameGroup),isDirectory:true)
        try ensureGroup(game)
        let oldName=clean(label)+" - "+String(id.uuidString.prefix(8))
        let legacy=[game.appendingPathComponent(oldName,isDirectory:true),root.appendingPathComponent(oldName,isDirectory:true)]
        let destination=unique(game,clean(slot))
        let parts=[game.lastPathComponent,destination.lastPathComponent]
        let receiptData=try JSONEncoder().encode(parts)
        if alreadyPublished(id,"result") {
            // Migrate existing extracted edits, not the untouched private ZIP.
            // If the user moved/deleted the old public copy, respect that.
            guard let old=legacy.first(where:{fm.fileExists(atPath:$0.path)}) else{return}
            let oldValues=try old.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            guard oldValues.isDirectory==true,oldValues.isSymbolicLink != true else{throw WorkerError.invalid("Invalid legacy workspace")}
            let extracted=old.appendingPathComponent("Extracted",isDirectory:true)
            let values=try extracted.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            guard values.isDirectory==true,values.isSymbolicLink != true else{throw WorkerError.invalid("Legacy extraction unavailable, keep existing ZIP or import it manually")}
            try fm.moveItem(at:extracted,to:destination)
            do {try receiptData.write(to:workspaceReceipt(id),options:[.atomic,.completeFileProtection])}
            catch {try? fm.moveItem(at:destination,to:extracted);throw error}
            // Remove a public ZIP only when it is identical to the protected
            // private original. Any user-modified ZIP or other file stays.
            let zip=old.appendingPathComponent("result-decrypt.zip")
            if let v=try? zip.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),v.isRegularFile==true,v.isSymbolicLink != true,
                fm.contentsEqual(atPath:zip.path,andPath:source.path) {try? fm.removeItem(at:zip)}
            if (try? fm.contentsOfDirectory(atPath:old.path).isEmpty)==true {try? fm.removeItem(at:old)}
            return
        }
        let temp=staging.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try mkdir(temp);defer{try? fm.removeItem(at:temp)}
        let size=try source.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard size>0,size<=WorkerClient.maxRemoteInput else{throw WorkerError.invalid("Result exceeds extraction limit")}
        try SaveOwner.extractArchive(at:source,to:temp)
        _=try SaveWorkspace.roots(temp)
        try fm.moveItem(at:temp,to:destination)
        do {try receiptData.write(to:workspaceReceipt(id),options:[.atomic,.completeFileProtection])}
        catch {try? fm.removeItem(at:destination);throw error}
    }
    // Return a warning if extraction fails; the original result ZIP is
    // still made available. Never publish a partially extracted directory.
    func publishResult(id:UUID,source:URL,operation:String,label:String,gameGroup:String? = nil,regionTitle:String?=nil)throws->String? {
        try initialize()
        let category:String
        switch operation {
        case "decrypt":category="Decrypted"
        case "encrypt":category="Encrypted"
        case "resign":category="Resigned"
        default:throw WorkerError.invalid("Unsupported public result type")
        }
        let categoryRoot=documents.appendingPathComponent(category,isDirectory:true)
        let name=clean(label)+" - "+String(id.uuidString.prefix(8))
        let group=operation=="decrypt" ? gameGroup.map{categoryRoot.appendingPathComponent(clean($0),isDirectory:true)} : nil
        if alreadyPublished(id,"result") {
            if let group {try groupExisting(id:id,parent:categoryRoot,group:group,oldName:name)}
            return nil
        }
        if let group {try ensureGroup(group)}
        let parent=group ?? categoryRoot
        let temp=staging.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try mkdir(temp)
        defer{try? fm.removeItem(at:temp)}
        let filename=regionTitle.flatMap{title in
            GarlicCore.Operation(rawValue:operation).flatMap{SaveGameGrouping.regionResultFilename(label:label,target:title,operation:$0)}
        } ?? ("result-"+operation+".zip")
        let zip=temp.appendingPathComponent(filename)
        try copyProtected(source,to:zip)
        let extracted=temp.appendingPathComponent("Extracted",isDirectory:true)
        var warning:String?
        do {
            try mkdir(extracted)
            let size=try zip.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
            guard size>0,size<=WorkerClient.maxRemoteInput else{throw WorkerError.invalid("Result exceeds automatic extraction limit")}
            try SaveOwner.extractArchive(at:zip,to:extracted)
        } catch {
            try? fm.removeItem(at:extracted)
            warning="Result ZIP published, but automatic extraction failed: \(error.localizedDescription)"
        }
        let destination=unique(parent,name)
        try fm.moveItem(at:temp,to:destination)
        do {
            try rememberLocation(id,"result",destination)
            try mark(id,"result")
        } catch {
            try? fm.removeItem(at:destination)
            try? fm.removeItem(at:locationReceipt(id,"result"))
            throw error
        }
        if group != nil {try mark(id,"grouped-result")}
        return warning
    }
}
