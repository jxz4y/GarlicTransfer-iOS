import Foundation
import CryptoKit
import GarlicCore

/// The authenticated API request stops at its redirect. The signed storage
/// URL is downloaded separately, without GitHub credentials or cookies.
private final class UpdateDownloadDelegate:NSObject,URLSessionDownloadDelegate,@unchecked Sendable {
    let limit:Int64
    let progress:@Sendable (Double)async->Void
    init(limit:Int64,progress:@escaping @Sendable (Double)async->Void) {
        self.limit=limit;self.progress=progress
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping @Sendable(URLRequest?)->Void){completionHandler(nil)}
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didFinishDownloadingTo location:URL){}
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didWriteData bytesWritten:Int64,totalBytesWritten:Int64,totalBytesExpectedToWrite:Int64) {
        guard totalBytesWritten<=limit,totalBytesExpectedToWrite<=limit else{downloadTask.cancel();return}
        let expected=totalBytesExpectedToWrite>0 ? totalBytesExpectedToWrite : limit
        let fraction=min(0.99,Double(totalBytesWritten)/Double(expected))
        Task {await progress(fraction)}
    }
}
enum UpdateIPADownload {
    struct Receipt:Sendable {
        let file:URL
        let size:UInt64
        let sha256:String

        func verify()throws {
            let info=try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
            guard info.isRegularFile==true,info.isSymbolicLink != true else {
                throw WorkerError.invalid("Update checksum did not match GitHub. Download discarded.")
            }
            _=try DiskSaveIO.verifyDownloadedCopy(file,size:size,sha256:sha256)
        }
    }

    static func fetch(build:AvailableAppBuild,token:String?=nil,progress:@escaping @Sendable (Double)async->Void)async throws->Receipt {
        let ipa:Data
        if build.hasVerifiedRawIPAArtifact {
            do {
                ipa=try await verifiedBytes(build:build,token:token,raw:true,progress:progress)
            } catch {
                try Task.checkCancellation()
                // A read-only raw artifact failure can safely fall back to
                // the original ZIP, which has its own size and checksum.
                ipa=try await verifiedBytes(build:build,token:token,raw:false,progress:progress)
            }
        } else {
            ipa=try await verifiedBytes(build:build,token:token,raw:false,progress:progress)
        }
        try Task.checkCancellation()
        let checksum=SHA256.hash(data:ipa).map{String(format:"%02x",$0)}.joined()
        let file=try store(ipa,build:build)
        return Receipt(file:file,size:UInt64(ipa.count),sha256:checksum)
    }

    private static func store(_ ipa:Data,build:AvailableAppBuild)throws->URL {
        let fm=FileManager.default
        let root=fm.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("Updates",isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        let values=try root.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard values.isDirectory==true,values.isSymbolicLink != true else{throw WorkerError.invalid("Updates folder is not a regular directory.")}
        // Prepared IPAs are isolated by immutable run ID. Never move or
        // overwrite an ordinary update or a different prepared artifact.
        if build.isRawPreparedArtifact {
            guard build.isActionsArtifact,build.runID>0,
                  build.assetName.range(of:#"\AGarlicTransfer-iOS-[0-9]+\.[0-9]+\.[0-9]+(-b[0-9]+)?\.ipa\z"#,options:.regularExpression) != nil else {
                throw WorkerError.invalid("Invalid prepared IPA metadata.")
            }
            let directory=root.appendingPathComponent("Prepared-\(build.runID)",isDirectory:true)
            if !fm.fileExists(atPath:directory.path) {try fm.createDirectory(at:directory,withIntermediateDirectories:false)}
            let info=try directory.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            guard info.isDirectory==true,info.isSymbolicLink != true else{throw WorkerError.invalid("Invalid prepared IPA metadata.")}
            let target=directory.appendingPathComponent(build.assetName)
            if fm.fileExists(atPath:target.path) {
                let info=try target.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                guard info.isRegularFile==true,info.isSymbolicLink != true,info.fileSize==ipa.count,
                      try Data(contentsOf:target,options:.mappedIfSafe)==ipa else {
                    throw WorkerError.invalid("Update checksum did not match GitHub. Download discarded.")
                }
                return target
            }
            try Task.checkCancellation()
            try ipa.write(to:target,options:[.withoutOverwriting,.completeFileProtection])
            return target
        }
        // Organize by marketing version first. A version with a single
        // downloaded build has a plain IPA; additional builds get folders.
        let versionFolder=root.appendingPathComponent(build.version.version,isDirectory:true)
        try fm.createDirectory(at:versionFolder,withIntermediateDirectories:true)
        let versionValues=try versionFolder.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard versionValues.isDirectory==true,versionValues.isSymbolicLink != true else{throw WorkerError.invalid("Updates version folder is not a regular directory.")}
        let filename=build.version.ipaFilename
        let direct=versionFolder.appendingPathComponent(filename)
        let marker=versionFolder.appendingPathComponent(".build-number")
        func reserveFolder(_ stem:String)throws->URL {
            for index in 1...1000 {
                try Task.checkCancellation()
                let name=index==1 ? stem : "\(stem) (\(index))"
                let candidate=versionFolder.appendingPathComponent(name,isDirectory:true)
                do {
                    try fm.createDirectory(at:candidate,withIntermediateDirectories:false)
                    return candidate
                } catch let error as NSError {
                    guard error.domain==NSCocoaErrorDomain,error.code==CocoaError.Code.fileWriteFileExists.rawValue else{throw error}
                }
            }
            throw WorkerError.invalid("Too many downloaded copies of this build.")
        }
        let children=try fm.contentsOfDirectory(at:versionFolder,includingPropertiesForKeys:nil,options:[.skipsHiddenFiles])
        let hasBuildFolders=children.contains{$0.lastPathComponent.hasPrefix("Build ") || $0.lastPathComponent.hasPrefix("Previous build")}
        if fm.fileExists(atPath:direct.path) {
            let info=try direct.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            guard info.isRegularFile==true,info.isSymbolicLink != true else{throw WorkerError.invalid("Existing update is not a regular IPA file.")}
            let markerInfo=try? marker.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            let oldBuild:Int? = (markerInfo?.isRegularFile==true && markerInfo?.isSymbolicLink != true && (markerInfo?.fileSize ?? 100)>0 && (markerInfo?.fileSize ?? 100)<32) ? (try? String(contentsOf:marker,encoding:.utf8)).flatMap{Int($0)} : nil
            if oldBuild==build.version.build,info.fileSize==ipa.count,let existing=try? Data(contentsOf:direct,options:.mappedIfSafe),existing==ipa {return direct}
            let previous=try reserveFolder(oldBuild.flatMap{$0>0 ? "Build \($0)" : nil} ?? "Previous build")
            do {
                try fm.moveItem(at:direct,to:previous.appendingPathComponent(filename))
            } catch {
                try? fm.removeItem(at:previous)
                throw error
            }
            try? fm.removeItem(at:marker)
        } else if !hasBuildFolders {
            // Write the marker first so a successfully saved plain IPA always
            // has its original build number available for a later migration.
            try Data(String(build.version.build).utf8).write(to:marker,options:[.atomic,.completeFileProtection])
            let staged=versionFolder.appendingPathComponent(".download-"+UUID().uuidString)
            defer{try? fm.removeItem(at:staged)}
            try ipa.write(to:staged,options:[.atomic,.completeFileProtection])
            try Task.checkCancellation()
            try fm.moveItem(at:staged,to:direct)
            return direct
        }
        let directory=try reserveFolder("Build \(build.version.build)")
        let target=directory.appendingPathComponent(filename)
        do {
            try ipa.write(to:target,options:[.atomic,.completeFileProtection])
            return target
        } catch {
            try? fm.removeItem(at:directory)
            throw error
        }
    }
    private static func verifiedBytes(build:AvailableAppBuild,token:String?,raw:Bool,progress:@escaping @Sendable (Double)async->Void)async throws->Data {
        let limit:Int64=128*1024*1024
        guard build.artifactID>0,build.size>0,build.size<=limit else{throw WorkerError.invalid("Update artifact exceeds the 128 MiB limit.")}
        let configuration=URLSessionConfiguration.ephemeral
        OnlineNetworkSettings.apply(OnlineNetworkSettings.savedProxy,to:configuration)
        configuration.urlCache=nil;configuration.httpCookieStorage=nil;configuration.httpShouldSetCookies=false
        configuration.urlCredentialStorage=nil
        configuration.timeoutIntervalForRequest=30;configuration.timeoutIntervalForResource=1800
        let expectedSize=raw ? (build.rawIPAArtifactSize ?? 0) : build.size
        let expectedDigest=raw ? build.rawIPAArtifactDigest : build.digest
        guard expectedSize>0,expectedSize<=limit,let expectedDigest else{throw WorkerError.invalid("Release checksum missing.")}
        let delegate=UpdateDownloadDelegate(limit:expectedSize,progress:progress)
        let session=URLSession(configuration:configuration,delegate:delegate,delegateQueue:nil)
        defer{session.finishTasksAndInvalidate()}
        let url:URL
        if build.isActionsArtifact {
            guard let token,!token.isEmpty else{throw WorkerError.invalid("Add an Actions read-only token first.")}
            url=try await (raw ? ActionsUpdateCheck.rawIPAURL(build:build,token:token) : ActionsUpdateCheck.archiveURL(build:build,token:token))
        } else {url=try await FeatherUpdateDownload.publicAssetURL(build:build)}
        try Task.checkCancellation()
        await progress(0)
        // New request, no Authorization header. Redirects remain disabled.
        let (temporary,downloadResponse)=try await session.download(for:URLRequest(url:url))
        defer{try? FileManager.default.removeItem(at:temporary)}
        guard let result=downloadResponse as? HTTPURLResponse,result.statusCode==200 else {
            throw WorkerError.invalid("Artifact download failed. Check for updates and retry.")
        }
        let size=try temporary.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard size>0,Int64(size)==expectedSize,Int64(size)<=limit else{throw WorkerError.invalid("Downloaded IPA size does not match the release.")}
        try Task.checkCancellation()
        await progress(1)
        let work=Task.detached(priority:.utility) {
            let data=try Data(contentsOf:temporary,options:.mappedIfSafe)
            let actual="sha256:"+SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
            guard actual==expectedDigest.lowercased() else{throw WorkerError.invalid("Update checksum did not match GitHub. Download discarded.")}
            try Task.checkCancellation()
            return try build.isActionsArtifact && !build.isRawPreparedArtifact && !raw ? SaveOwner.updateIPA(data,expected:build.version) : SaveOwner.validateRawUpdateIPA(data,expected:build.version)
        }
        return try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
    }

}
