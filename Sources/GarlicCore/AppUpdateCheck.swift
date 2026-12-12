import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

public struct AppBuildVersion:Comparable,Sendable {
    public let version:String
    public let build:Int
    private let components:[Int]
    public init?(version:String,build:Int) {
        let parts=version.split(separator:".",omittingEmptySubsequences:false)
        let numbers=parts.compactMap{part in part.utf8.allSatisfy{(48...57).contains($0)} ? Int(part) : nil}
        guard parts.count==3,numbers.count==3,build>0 else{return nil}
        self.version=numbers.map(String.init).joined(separator:".")
        self.components=numbers;self.build=build
    }
    public init?(artifact:String) {
        let prefix="GarlicTransfer-iOS-prototype-unsigned-v"
        guard artifact.hasPrefix(prefix) else{return nil}
        let fields=artifact.dropFirst(prefix.count).components(separatedBy:"-b")
        guard fields.count==2,fields[1].utf8.allSatisfy({(48...57).contains($0)}),let build=Int(fields[1]) else{return nil}
        self.init(version:fields[0],build:build)
    }
    public var ipaFilename:String {"GarlicTransfer-iOS-\(version).ipa"}
    public init?(ipaFilename:String,build:Int) {
        let prefix="GarlicTransfer-iOS-"
        guard ipaFilename.hasPrefix(prefix),ipaFilename.hasSuffix(".ipa") else{return nil}
        let version=String(ipaFilename.dropFirst(prefix.count).dropLast(4))
        self.init(version:version,build:build)
        guard self.ipaFilename==ipaFilename else{return nil}
    }
    public static func <(lhs:Self,rhs:Self)->Bool {
        if lhs.components != rhs.components {return lhs.components.lexicographicallyPrecedes(rhs.components)}
        return lhs.build<rhs.build
    }
}
public struct AvailableAppBuild:Sendable {
    public let version:AppBuildVersion
    public let runID:Int64
    public let artifactID:Int64
    public let digest:String?
    public let size:Int64
    public let assetName:String
    public let tag:String
    public var isPrerelease:Bool = false
    public var isActionsArtifact:Bool = false
    public var rawIPAArtifactID:Int64? = nil
    public var rawIPAArtifactSize:Int64? = nil
    public var rawIPAArtifactDigest:String? = nil
    public var isRawPreparedArtifact:Bool = false
    public var supportsDirectSigner:Bool {!isRawPreparedArtifact && (!isActionsArtifact || rawIPAArtifactID != nil)}
    public var hasVerifiedRawIPAArtifact:Bool {
        guard isActionsArtifact,!isRawPreparedArtifact,let id=rawIPAArtifactID,id>0,id != artifactID,
              let size=rawIPAArtifactSize,size>0,size<=128*1024*1024,
              let digest=rawIPAArtifactDigest,digest.range(of:"^sha256:[0-9a-f]{64}$",options:.regularExpression) != nil else{return false}
        return true
    }
    /// Actions build numbers increase independently of marketing version.
    /// Public releases retain semantic version ordering.
    public func isNewer(than installed:AppBuildVersion)->Bool {
        isActionsArtifact ? version.build > installed.build : version > installed
    }
    public var page:URL {
        if isActionsArtifact {return URL(string:"https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/\(runID)")!}
        return URL(string:"https://github.com/jxz4y/GarlicTransfer-iOS/releases/tag/\(tag)")!
    }
    public var downloadURL:URL {URL(string:"https://github.com/jxz4y/GarlicTransfer-iOS/releases/download/\(tag)/\(assetName)")!}
}
/// Input must come from the signature-verified public update check.
public struct PublicUpdateNotice:Identifiable,Sendable {
    public let installed:AppBuildVersion
    public let latest:AppBuildVersion
    public var id:String {"\(latest.version):\(latest.build)"}
    public static func make(installed:AppBuildVersion?,latest:AvailableAppBuild?,lastShown:String)->Self? {
        guard let installed,let latest,!latest.isActionsArtifact,!latest.isPrerelease,
              !latest.tag.hasPrefix("ios-build-"),latest.isNewer(than:installed) else{return nil}
        let notice=Self(installed:installed,latest:latest.version)
        return notice.id == lastShown ? nil : notice
    }
}
public enum InstalledReleaseStatus:Equatable,Sendable {
    case unknown, newerUnpublished, outdated, prerelease, devBuild, current
    public static func resolve(installed:AppBuildVersion?,latest:AvailableAppBuild?)->Self {
        guard let installed,let latest else{return .unknown}
        if latest.isNewer(than:installed) {return .outdated}
        if latest.isActionsArtifact {
            if latest.version.build < installed.build {return .newerUnpublished}
            return latest.version == installed ? .devBuild : .unknown
        }
        if latest.version<installed {return .newerUnpublished}
        return latest.isPrerelease ? .prerelease : .current
    }
}
private final class NoUpdateRedirect:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping @Sendable(URLRequest?)->Void){completionHandler(nil)}
}
public enum AppUpdateCheck {
    /// Never display raw server response bodies, credentials, or request headers.
    public static func failureMessage(status:Int,stage:String,rateRemaining:String?,retryAfter:String?,secondaryLimit:Bool=false)->String {
        if status==429 || (status==403 && (rateRemaining=="0" || retryAfter != nil || secondaryLimit)) {
            return "GitHub rate limit reached (HTTP \(status), \(stage)). Try again later."
        }
        switch status {
        case 401:return "GitHub token rejected (HTTP 401). Replace the invalid or expired token."
        case 403:return "GitHub access forbidden (HTTP 403, \(stage)). Grant Actions read-only permission for jxz4y/GarlicTransfer-iOS."
        case 404:return "GitHub resource not found or private access denied (HTTP 404, \(stage)). Verify the token's resource owner, selected repository and Actions read permission."
        default:return "Update check failed (GitHub HTTP \(status), \(stage))."
        }
    }
    private struct APIError:Decodable {let message:String}
    private struct Release:Decodable {
        struct Asset:Decodable {
            let id:Int64
            let name:String
            let state:String
            let digest:String?
            let label:String?
            let size:Int64
        }
        let tag_name:String
        let draft:Bool
        let prerelease:Bool?
        let name:String?
        let body:String?
        let assets:[Asset]
        var isPrerelease:Bool {
            prerelease == true || [name ?? "",tag_name].contains {
                $0.range(of:#"(?i)(?<![a-z])(alpha|beta)(?![a-z])"#,options:.regularExpression) != nil
            }
        }
    }
    /// Only accept release assets generated after the pre-public cleanup.
    static func latestPublicBuild(_ data:Data,trustedSigningKeys:[Data]?=nil)throws->AvailableAppBuild? {
        guard data.count<=4*1024*1024 else{throw WorkerError.invalid("Update list too large.")}
        let releases=try JSONDecoder().decode([Release].self,from:data)
        var best:AvailableAppBuild?
        var bestVersionTagged:AvailableAppBuild?
        for release in releases where !release.draft {
            if !release.tag_name.hasPrefix("ios-build-") {
                if let candidate=versionTaggedBuild(release,trustedSigningKeys:trustedSigningKeys),isPreferred(candidate,over:bestVersionTagged) {bestVersionTagged=candidate}
                continue
            }
            // Historical metadata can be parsed for compatibility tests. The
            // live public channel always requires an independent signature.
            guard trustedSigningKeys == nil else{continue}
            let suffix=release.tag_name.dropFirst("ios-build-".count)
            let fields=suffix.components(separatedBy:"-b")
            guard (1...2).contains(fields.count),let run=Int64(fields[0]),run>0,
                fields[0]==String(run) else{continue}
            let taggedBuild:Int?
            if fields.count==2 {
                guard let number=Int(fields[1]),number>=108,fields[1]==String(number) else{continue}
                taggedBuild=number
            } else {taggedBuild=nil}
            for asset in release.assets where asset.state=="uploaded" && asset.id>0 && asset.size>0 && asset.size<=128*1024*1024 {
                guard asset.name.hasSuffix(".ipa"),
                    let digest=asset.digest?.lowercased(),digest.range(of:"^sha256:[0-9a-f]{64}$",options:.regularExpression) != nil else{continue}
                let version:AppBuildVersion
                if let taggedBuild {
                    guard let parsed=AppBuildVersion(ipaFilename:asset.name,build:taggedBuild) else{continue}
                    version=parsed
                } else {
                    // Support previously published version/build filenames.
                    guard let parsed=AppBuildVersion(artifact:String(asset.name.dropLast(4))),parsed.build>=105,
                        asset.name=="GarlicTransfer-iOS-prototype-unsigned-v\(parsed.version)-b\(parsed.build).ipa" else{continue}
                    version=parsed
                }
                let candidate=AvailableAppBuild(version:version,runID:run,artifactID:asset.id,digest:digest,size:asset.size,assetName:asset.name,tag:release.tag_name,isPrerelease:release.isPrerelease)
                if isPreferred(candidate,over:best) {best=candidate}
            }
        }
        // A numbered public release starts the public version sequence. Older
        // development tags may have a higher marketing version and must not
        // supersede it. Retain the legacy channel only as a fallback.
        return bestVersionTagged ?? best
    }
    private static func isPreferred(_ candidate:AvailableAppBuild,over best:AvailableAppBuild?)->Bool {
        guard let best else{return true}
        return best.version<candidate.version ||
            (best.version==candidate.version && best.isPrerelease && !candidate.isPrerelease) ||
            (best.version==candidate.version && best.isPrerelease==candidate.isPrerelease && best.runID<candidate.runID)
    }
    private static func versionTaggedBuild(_ release:Release,trustedSigningKeys:[Data]?)->AvailableAppBuild? {
        let tag=release.tag_name
        guard tag.range(of:#"^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-beta\.[1-9][0-9]*)?\z"#,options:.regularExpression) != nil else{return nil}
        let fields=tag.dropFirst().components(separatedBy:"-beta.")
        let isBeta=fields.count==2
        guard (release.prerelease == true)==isBeta else{return nil}
        let proof=trustedSigningKeys.flatMap { keys in
            keys.isEmpty ? nil : updateSigningProof(release.body ?? "")
        }
        guard trustedSigningKeys == nil || proof != nil else{return nil}
        let base="GarlicTransfer-iOS-\(fields[0])"
        let pattern=#"^SHA-256 checksum \(build ([1-9][0-9]*), run ([1-9][0-9]*)\)$"#
        var best:AvailableAppBuild?
        for checksum in release.assets where checksum.state=="uploaded" && checksum.id>0 && checksum.size>0 && checksum.size<=4096 {
            guard let label=checksum.label,label.range(of:pattern,options:.regularExpression) != nil else{continue}
            let metadata=label.dropFirst("SHA-256 checksum (build ".count).dropLast().components(separatedBy:", run ")
            guard metadata.count==2,let build=Int(metadata[0]),build>=108,let run=Int64(metadata[1]),run>0,
                  let version=AppBuildVersion(version:fields[0],build:build),version.version==fields[0] else{continue}
            let filename=String(checksum.name.dropLast(7))
            guard checksum.name==filename+".sha256",
                  filename==base+".ipa" || filename==base+"-b\(build).ipa",
                  release.assets.filter({$0.name==checksum.name && $0.state=="uploaded"}).count==1 else{continue}
            let assets=release.assets.filter{$0.name==filename && $0.state=="uploaded" && $0.id>0 && $0.size>0 && $0.size<=128*1024*1024}
            guard assets.count==1,let asset=assets.first,let digest=asset.digest?.lowercased(),
                  digest.range(of:"^sha256:[0-9a-f]{64}$",options:.regularExpression) != nil else{continue}
            let candidate=AvailableAppBuild(version:version,runID:run,artifactID:asset.id,digest:digest,size:asset.size,assetName:asset.name,tag:tag,isPrerelease:isBeta)
            if let trustedSigningKeys,let proof,
               !validUpdateSignature(candidate,source:proof.source,signature:proof.signature,keys:trustedSigningKeys) {continue}
            if isPreferred(candidate,over:best) {best=candidate}
        }
        return best
    }
    /// Match the exact publicly visible signed release, not simply the latest tag.
    static func publishedReleaseMatches(_ data:Data,prepared:PreparedPublicUpdate,signature:String,keys:[Data])->Bool {
        guard data.count<=4*1024*1024,let release=try? JSONDecoder().decode(Release.self,from:data),
              !release.draft,release.tag_name==prepared.tag,
              let proof=updateSigningProof(release.body ?? ""),proof.source==prepared.source,
              proof.signature.base64EncodedString()==signature,
              let build=versionTaggedBuild(release,trustedSigningKeys:keys) else{return false}
        return build.version==prepared.version && build.runID==prepared.runID &&
            build.assetName==prepared.filename && build.size==prepared.size && build.digest=="sha256:"+prepared.sha256
    }
    static func updateSigningKeys(_ data:Data)->[Data] {
        guard data.count<=256,let text=String(data:data,encoding:.utf8) else{return []}
        let lines=text.split(whereSeparator:\.isNewline)
        guard (1...4).contains(lines.count) else{return []}
        let prefix=Data([0x30,0x2a,0x30,0x05,0x06,0x03,0x2b,0x65,0x70,0x03,0x21,0x00])
        let keys=lines.compactMap { line -> Data? in
            guard let der=Data(base64Encoded:String(line)),der.count==44,der.starts(with:prefix),
                  der.base64EncodedString()==line else{return nil}
            return Data(der.suffix(32))
        }
        return keys.count==lines.count && Set(keys).count==keys.count ? keys : []
    }
    private static func updateSigningProof(_ body:String)->(source:String,signature:Data)? {
        guard body.utf8.count<=256*1024 else{return nil}
        let lines=body.split(whereSeparator:\.isNewline)
        func marker(_ name:String)->String? {
            let prefix="<!-- garlic-\(name):"
            let matches=lines.filter{$0.hasPrefix(prefix)}
            guard matches.count==1,let line=matches.first,line.hasSuffix(" -->") else{return nil}
            return String(line.dropFirst(prefix.count).dropLast(4))
        }
        guard let source=marker("source"),source.range(of:#"\A[0-9a-f]{40}\z"#,options:.regularExpression) != nil,
              let encoded=marker("update-signature"),encoded.utf8.count==88,
              let signature=Data(base64Encoded:encoded),signature.count==64,signature.base64EncodedString()==encoded else{return nil}
        return (source,signature)
    }
    private static func validUpdateSignature(_ build:AvailableAppBuild,source:String,signature:Data,keys:[Data])->Bool {
        #if canImport(CryptoKit)
        guard let digest=build.digest else{return false}
        // Keep the exact ASCII field order and final newline in sync with UpdateSigning.py.
        let fields=["garlictransfer-ios-update-v1","jxz4y/GarlicTransfer-iOS","dev.garlictransfer.ios",build.tag,
                    build.version.version,String(build.version.build),String(build.runID),source,build.assetName,
                    String(build.size),String(digest.dropFirst("sha256:".count))]
        let message=Data((fields.joined(separator:"\n")+"\n").utf8)
        return keys.contains { raw in
            guard let key=try? Curve25519.Signing.PublicKey(rawRepresentation:raw) else{return false}
            return key.isValidSignature(signature,for:message)
        }
        #else
        return false
        #endif
    }
    public static func latest()async throws->AvailableAppBuild? {
        guard let keyFile=Bundle.main.url(forResource:"UpdateSigningKeys",withExtension:"txt"),
              let keyData=try? Data(contentsOf:keyFile) else {
            throw WorkerError.invalid("Public updates are not available yet.")
        }
        let signingKeys=updateSigningKeys(keyData)
        guard !signingKeys.isEmpty else{throw WorkerError.invalid("Public updates are not available yet.")}
        let config=URLSessionConfiguration.ephemeral
        OnlineNetworkSettings.apply(OnlineNetworkSettings.savedProxy,to:config)
        config.timeoutIntervalForRequest=15;config.timeoutIntervalForResource=30
        config.urlCache=nil;config.httpCookieStorage=nil;config.httpShouldSetCookies=false;config.urlCredentialStorage=nil
        let session=URLSession(configuration:config,delegate:NoUpdateRedirect(),delegateQueue:nil)
        defer{session.finishTasksAndInvalidate()}
        var req=URLRequest(url:URL(string:"https://api.github.com/repos/jxz4y/GarlicTransfer-iOS/releases?per_page=30")!)
        req.setValue("application/vnd.github+json",forHTTPHeaderField:"Accept")
        req.setValue("2022-11-28",forHTTPHeaderField:"X-GitHub-Api-Version")
        let (data,response)=try await session.data(for:req)
        guard let http=response as? HTTPURLResponse else{throw WorkerError.invalid("Invalid GitHub response")}
        if http.statusCode==404 {throw WorkerError.invalid("Public updates are not available yet.")}
        if http.statusCode==403 && http.value(forHTTPHeaderField:"X-RateLimit-Remaining")=="0" || http.statusCode==429 {
            throw WorkerError.invalid("GitHub rate limit reached. Try again later.")
        }
        guard http.statusCode==200 else{throw WorkerError.invalid("Public update check failed (HTTP \(http.statusCode)).")}
        return try latestPublicBuild(data,trustedSigningKeys:signingKeys)
    }
}


public enum PublicReleaseType:String,Hashable,Sendable {
    case stable, prerelease
}

public struct PublicPublishingDraft:Sendable {
    public let version:AppBuildVersion
    public let notes:String
    public let updateREADME:Bool
    public let previewMultipleBuilds:Bool
    public init?(version:String,build:String,notes:String,updateREADME:Bool,previewMultipleBuilds:Bool=false) {
        guard let n=Int(build),n>=108,n<=999999999,build==String(n),
              let parsed=AppBuildVersion(version:version,build:n),parsed.version==version,
              version.utf8.count<=29,notes.utf8.count<=4000,
              !notes.contains("<!--"),!notes.contains("-->") else{return nil}
        guard !previewMultipleBuilds || n>=110 else{return nil}
        self.version=parsed;self.notes=notes;self.updateREADME=updateREADME;self.previewMultipleBuilds=previewMultipleBuilds
    }
    public func inputs(type:PublicReleaseType,preview:Bool,prepare:Bool=false)->[String:String] {
        ["release_type":type.rawValue,"marketing_version":version.version,"build_number":String(version.build),
         "release_notes":notes,"update_readme":String(updateREADME),"preview_only":String(preview),
         "preview_multiple_builds":String(preview && previewMultipleBuilds && type == .stable),
         "prepare_public_build":String(prepare && !preview)]
    }
}

/// Exact canonical signing file from a successful preparation. No private key.
public struct PreparedPublicUpdate:Equatable,Sendable {
    public let metadata:Data
    public let version:AppBuildVersion
    public let runID:Int64
    public let source:String
    public let tag:String
    public let filename:String
    public let size:Int64
    public let sha256:String
    public static func parse(_ data:Data)->Self? {
        guard data.count<=4096,let text=String(data:data,encoding:.ascii),text.hasSuffix("\n") else{return nil}
        let fields=text.dropLast().components(separatedBy:"\n")
        func matches(_ value:String,_ pattern:String)->Bool {value.range(of:pattern,options:.regularExpression) != nil}
        guard fields.count==11,fields[0]=="garlictransfer-ios-update-v1",
              fields[1]=="jxz4y/GarlicTransfer-iOS",fields[2]=="dev.garlictransfer.ios",
              let build=Int(fields[5]),build>=108,build<=999999999,String(build)==fields[5],
              let version=AppBuildVersion(version:fields[4],build:build),version.version==fields[4],fields[4].utf8.count<=29,
              let run=Int64(fields[6]),run>0,String(run)==fields[6],
              matches(fields[7],#"\A[0-9a-f]{40}\z"#),
              let size=Int64(fields[9]),size>0,size<=128*1024*1024,String(size)==fields[9],
              matches(fields[10],#"\A[0-9a-f]{64}\z"#) else{return nil}
        let stable=fields[3]=="v"+version.version
        let betaPrefix="v"+version.version+"-beta."
        guard stable || (fields[3].hasPrefix(betaPrefix) && matches(String(fields[3].dropFirst(betaPrefix.count)),#"\A[1-9][0-9]*\z"#)) else{return nil}
        let name=stable && version.version=="0.4.23" ? version.ipaFilename : "GarlicTransfer-iOS-\(version.version)-b\(build).ipa"
        guard fields[8]==name else{return nil}
        return Self(metadata:data,version:version,runID:run,source:fields[7],tag:fields[3],filename:name,size:size,sha256:fields[10])
    }
    public func verifies(signature:String,keys:[Data])->Bool {
        #if canImport(CryptoKit)
        guard signature.utf8.count==88,let raw=Data(base64Encoded:signature),raw.count==64,raw.base64EncodedString()==signature else{return false}
        return keys.contains { data in
            guard let key=try? Curve25519.Signing.PublicKey(rawRepresentation:data) else{return false}
            return key.isValidSignature(raw,for:metadata)
        }
        #else
        return false
        #endif
    }
    public func verifiesWithBundledKeys(signature:String)->Bool {
        guard let file=Bundle.main.url(forResource:"UpdateSigningKeys",withExtension:"txt"),
              let data=try? Data(contentsOf:file) else{return false}
        return verifies(signature:signature,keys:AppUpdateCheck.updateSigningKeys(data))
    }
    public var runPage:URL {URL(string:"https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/\(runID)")!}
}

/// A successful read-only check is useful only for the exact prepared
/// metadata and signature sent to the specific GitHub dispatch.
public struct SignedPreparedPreflight:Equatable,Sendable {
    public let prepared:PreparedPublicUpdate
    public let signature:String
    public let checkRunID:Int64
    public init(prepared:PreparedPublicUpdate,signature:String,checkRunID:Int64) {
        self.prepared=prepared;self.signature=signature;self.checkRunID=checkRunID
    }
    public func matches(_ prepared:PreparedPublicUpdate,signature:String)->Bool {
        checkRunID>0 && checkRunID != prepared.runID && self.prepared==prepared && self.signature==signature
    }
}

public enum ActionsBuildChannel:String,Hashable,Sendable {
    case main
    case candidate="release-candidate"
    public static func persisted(_ value:String)->Self {
        value=="release/public-candidate" ? .candidate : (Self(rawValue:value) ?? .main)
    }
}

/// Optional authenticated Actions channel. The token is only used on api.github.com.
public enum ActionsUpdateCheck {
    private static let repo="jxz4y/GarlicTransfer-iOS"
    private struct Runs:Decodable {
        struct Run:Decodable {
            struct Repository:Decodable {let full_name:String}
            let id:Int64
            let head_sha:String
            let run_number:Int?
            let path:String?
            let head_branch:String?
            let event:String?
            let conclusion:String?
            let head_repository:Repository?
        }
        let workflow_runs:[Run]
    }
    private struct Artifacts:Decodable {
        struct Artifact:Decodable {
            let id:Int64
            let name:String
            let size_in_bytes:Int64
            let expired:Bool
            let digest:String?
        }
        let artifacts:[Artifact]
    }
    public static func versionFromProject(_ data:Data,runNumber:Int?=nil)->AppBuildVersion? {
        guard data.count<=65536,let source=String(data:data,encoding:.utf8) else{return nil}
        func value(_ key:String)->String? {
            let matches=source.split(separator:"\n").map{$0.trimmingCharacters(in:.whitespacesAndNewlines)}.filter{$0.hasPrefix(key+":")}
            guard matches.count==1 else{return nil}
            return matches[0].dropFirst(key.count+1).trimmingCharacters(in:.whitespacesAndNewlines)
        }
        guard let version=value("MARKETING_VERSION"),let number=value("CURRENT_PROJECT_VERSION"),let build=Int(number),build>=108 else{return nil}
        // Older commits use the literal project build. New CI commits derive
        // the embedded number from the immutable workflow run number.
        if let rawOffset=value("GARLIC_CI_BUILD_OFFSET") {
            guard let offset=Int(rawOffset),offset>=0,let runNumber,runNumber>0 else{return nil}
            let (number,overflow)=offset.addingReportingOverflow(runNumber)
            guard !overflow,number>=build else{return nil}
            return AppBuildVersion(version:version,build:number)
        }
        return AppBuildVersion(version:version,build:build)
    }
    public static func artifactBuild(_ data:Data,version:AppBuildVersion,run:Int64)throws->AvailableAppBuild? {
        guard run>0,data.count<=4*1024*1024 else{throw WorkerError.invalid("Invalid Actions artifact list.")}
        let list=try JSONDecoder().decode(Artifacts.self,from:data)
        let name=String(version.ipaFilename.dropLast(4))
        for item in list.artifacts.sorted(by:{$0.id>$1.id}) where !item.expired && item.name==name && item.id>0 && item.size_in_bytes>0 && item.size_in_bytes<=128*1024*1024 {
            guard let digest=item.digest?.lowercased(),digest.range(of:"^sha256:[0-9a-f]{64}$",options:.regularExpression) != nil else{continue}
            // v7 archive:false names the artifact after the actual IPA.
            // Keep the ZIP ID/digest for older download and verification paths.
            let raw=list.artifacts.sorted(by:{$0.id>$1.id}).first {
                !$0.expired && $0.name==version.ipaFilename && $0.id>0 && $0.id != item.id &&
                $0.size_in_bytes>0 && $0.size_in_bytes<=128*1024*1024 &&
                $0.digest?.lowercased().range(of:"^sha256:[0-9a-f]{64}$",options:.regularExpression) != nil
            }
            return AvailableAppBuild(version:version,runID:run,artifactID:item.id,digest:digest,size:item.size_in_bytes,assetName:version.ipaFilename,tag:"",isPrerelease:true,isActionsArtifact:true,rawIPAArtifactID:raw?.id,rawIPAArtifactSize:raw?.size_in_bytes,rawIPAArtifactDigest:raw?.digest?.lowercased())
        }
        return nil
    }
    private static func session()->URLSession {
        let config=URLSessionConfiguration.ephemeral
        OnlineNetworkSettings.apply(OnlineNetworkSettings.savedProxy,to:config)
        config.timeoutIntervalForRequest=15;config.timeoutIntervalForResource=30
        config.urlCache=nil;config.httpCookieStorage=nil;config.httpShouldSetCookies=false;config.urlCredentialStorage=nil
        return URLSession(configuration:config,delegate:NoUpdateRedirect(),delegateQueue:nil)
    }
    private static func apiRequest(_ path:String,token:String)->URLRequest {
        var req=URLRequest(url:URL(string:"https://api.github.com/repos/\(repo)/\(path)")!,cachePolicy:.reloadIgnoringLocalCacheData)
        req.setValue("no-cache",forHTTPHeaderField:"Cache-Control")
        req.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        req.setValue("application/vnd.github+json",forHTTPHeaderField:"Accept")
        req.setValue("2022-11-28",forHTTPHeaderField:"X-GitHub-Api-Version")
        return req
    }
    private static func dispatchRequest(workflow:String,inputs:[String:String],token:String,ref:String="main")throws->URLRequest {
        guard !token.isEmpty,token.utf8.count<=512,token.utf8.allSatisfy({(33...126).contains($0)}) else {
            throw WorkerError.invalid("Add a valid GitHub token.")
        }
        var req=apiRequest("actions/workflows/\(workflow)/dispatches",token:token)
        req.httpMethod="POST"
        req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        req.httpBody=try JSONSerialization.data(withJSONObject:["ref":ref,"inputs":inputs])
        return req
    }
    public static func publicReleaseRequest(_ type:PublicReleaseType,token:String)throws->URLRequest {
        try dispatchRequest(workflow:"ios.yml",inputs:["release_type":type.rawValue],token:token)
    }
    // GitHub does not expose a fine-grained PAT's effective permissions via
    // the ordinary repository read endpoints. A separate dispatch-only,
    // no-job workflow verifies Actions write without building or publishing.
    public static func publishingPermissionRequest(token:String)throws->URLRequest {
        try dispatchRequest(workflow:"publishing-permission.yml",inputs:[:],token:token)
    }
    public static func canPublish(token:String)async throws->Bool {
        let req=try publishingPermissionRequest(token:token)
        let s=session()
        defer{s.invalidateAndCancel()}
        let (_,response)=try await s.data(for:req)
        guard let http=response as? HTTPURLResponse else{throw WorkerError.invalid("Invalid GitHub response.")}
        switch http.statusCode {
        case 200,204:return true
        case 401,404:return false
        case 403:
            if http.value(forHTTPHeaderField:"X-RateLimit-Remaining")=="0" || http.value(forHTTPHeaderField:"Retry-After") != nil {
                throw WorkerError.invalid("GitHub rate limit reached.")
            }
            return false
        default:throw WorkerError.invalid("Could not verify publishing access.")
        }
    }
    public static func publicReleaseRequest(_ type:PublicReleaseType,draft:PublicPublishingDraft,preview:Bool,prepare:Bool=false,token:String)throws->URLRequest {
        guard preview != prepare else {throw WorkerError.invalid("Choose preview or prepare. Live publishing is locked.")}
        return try dispatchRequest(workflow:"ios.yml",inputs:draft.inputs(type:type,preview:preview,prepare:prepare),token:token,ref:"release-candidate")
    }
    /// The current GitHub dispatch API returns the run created by this request.
    /// Never infer identity from the most recent run, version or timestamp.
    public static func dispatchedRunID(_ data:Data)throws->Int64 {
        struct Receipt:Decodable {let workflow_run_id:Int64;let run_url:String;let html_url:String}
        guard data.count<=65536,let receipt=try? JSONDecoder().decode(Receipt.self,from:data),
              receipt.workflow_run_id>0,
              receipt.run_url=="https://api.github.com/repos/\(repo)/actions/runs/\(receipt.workflow_run_id)",
              receipt.html_url=="https://github.com/\(repo)/actions/runs/\(receipt.workflow_run_id)" else {
            throw WorkerError.invalid("Could not confirm the release request. Check GitHub Actions before retrying.")
        }
        return receipt.workflow_run_id
    }
    public static func dispatchPublicRelease(_ type:PublicReleaseType,draft:PublicPublishingDraft,preview:Bool,prepare:Bool=false,token:String)async throws->Int64 {
        var req=try publicReleaseRequest(type,draft:draft,preview:preview,prepare:prepare,token:token)
        req.setValue("2026-03-10",forHTTPHeaderField:"X-GitHub-Api-Version")
        let s=session()
        defer{s.invalidateAndCancel()}
        let (data,response)=try await s.data(for:req)
        guard let http=response as? HTTPURLResponse else{throw WorkerError.invalid("Invalid GitHub response. Check Actions before retrying.")}
        switch http.statusCode {
        case 200:return try dispatchedRunID(data)
        case 401:throw WorkerError.invalid("Publishing token rejected. Check whether it has expired.")
        case 403,404:
            if http.value(forHTTPHeaderField:"X-RateLimit-Remaining")=="0" || http.value(forHTTPHeaderField:"Retry-After") != nil {
                throw WorkerError.invalid("GitHub rate limit reached. Check Actions before retrying.")
            }
            throw WorkerError.invalid("Publishing access denied. Grant Actions read and write access to GarlicTransfer-iOS.")
        case 422:throw WorkerError.invalid("GitHub rejected the release request. Check the workflow on main.")
        default:throw WorkerError.invalid("Could not confirm release request (HTTP \(http.statusCode)). Check Actions before retrying.")
        }
    }
    public static func preparedUpdate(runID:Int64,token:String)async throws->PreparedPublicUpdate {
        try await preparedArtifacts(runID:runID,token:token).0
    }
    public static func preparedDownloadBuild(_ prepared:PreparedPublicUpdate,token:String)async throws->AvailableAppBuild {
        let (verified,build)=try await preparedArtifacts(runID:prepared.runID,token:token)
        guard verified==prepared else{throw WorkerError.invalid("Invalid prepared IPA metadata.")}
        return build
    }
    private static func preparedArtifacts(runID:Int64,token:String)async throws->(PreparedPublicUpdate,AvailableAppBuild) {
        guard runID>0,!token.isEmpty,token.utf8.count<=512,token.utf8.allSatisfy({(33...126).contains($0)}) else{throw WorkerError.invalid("Invalid prepared run ID.")}
        let s=session()
        defer{s.invalidateAndCancel()}
        let root="actions/runs/\(runID)"
        func load(_ path:String)async throws->Data {
            let (data,response)=try await s.data(for:apiRequest(path,token:token))
            try check(response,stage:"Prepared IPA")
            guard data.count<=4*1024*1024 else{throw WorkerError.invalid("Invalid prepared IPA metadata.")}
            return data
        }
        struct Run:Decodable {
            struct Repository:Decodable {let full_name:String}
            let id:Int64
            let event:String,path:String,head_branch:String,head_sha:String,status:String,conclusion:String?
            let repository:Repository,head_repository:Repository
        }
        let run=try JSONDecoder().decode(Run.self,from:try await load(root))
        guard run.id==runID,run.event=="workflow_dispatch",["release-candidate","release/public-candidate"].contains(run.head_branch),
              [".github/workflows/ios.yml",".github/workflows/ios.yml@"+run.head_branch].contains(run.path),run.status=="completed",run.conclusion=="success",
              run.repository.full_name.lowercased()==repo.lowercased(),run.head_repository.full_name.lowercased()==repo.lowercased() else{
            throw WorkerError.invalid("Invalid prepared IPA metadata.")
        }
        struct Jobs:Decodable {
            struct Job:Decodable {let name:String,conclusion:String?}
            let total_count:Int
            let jobs:[Job]
        }
        let jobs=try JSONDecoder().decode(Jobs.self,from:try await load(root+"/jobs?filter=latest&per_page=100"))
        guard jobs.total_count==jobs.jobs.count,jobs.total_count<100,
              ["build","publishing-rehearsal"].allSatisfy({ name in
                  let matches=jobs.jobs.filter{$0.name==name}
                  return matches.count==1 && matches[0].conclusion=="success"
              }) else{throw WorkerError.invalid("Invalid prepared IPA metadata.")}
        struct Listed:Decodable {
            let total_count:Int
            let artifacts:[Artifacts.Artifact]
        }
        let list=try JSONDecoder().decode(Listed.self,from:try await load(root+"/artifacts?per_page=100"))
        guard list.total_count==list.artifacts.count,list.total_count<100,
              Set(list.artifacts.map(\.name)).count==list.artifacts.count,
              let item=list.artifacts.first(where:{$0.name=="update-signing.txt"}),!item.expired,item.id>0,
              item.size_in_bytes>0,item.size_in_bytes<=4096,
              let digest=item.digest,digest.range(of:#"\Asha256:[0-9a-f]{64}\z"#,options:.regularExpression) != nil,
              list.artifacts.contains(where:{$0.name=="publishing-rehearsal" && !$0.expired}) else{throw WorkerError.invalid("Invalid prepared IPA metadata.")}
        let url=try await artifactDownloadURL(id:item.id,token:token)
        // The storage request carries no GitHub token or cookies and follows no redirects.
        let (data,response)=try await s.data(for:URLRequest(url:url))
        guard (response as? HTTPURLResponse)?.statusCode==200,Int64(data.count)==item.size_in_bytes,
              let prepared=PreparedPublicUpdate.parse(data),prepared.runID==runID,prepared.source==run.head_sha else{throw WorkerError.invalid("Invalid prepared IPA metadata.")}
        #if canImport(CryptoKit)
        let actual="sha256:"+SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
        guard actual==digest,
              let raw=list.artifacts.first(where:{$0.name==prepared.filename && !$0.expired && $0.id>0 && $0.size_in_bytes==prepared.size && $0.digest=="sha256:"+prepared.sha256}) else{throw WorkerError.invalid("Invalid prepared IPA metadata.")}
        let build=AvailableAppBuild(version:prepared.version,runID:prepared.runID,artifactID:raw.id,digest:raw.digest,size:raw.size_in_bytes,assetName:prepared.filename,tag:prepared.tag,isPrerelease:prepared.tag != "v"+prepared.version.version,isActionsArtifact:true,isRawPreparedArtifact:true)
        return (prepared,build)
        #else
        throw WorkerError.invalid("Invalid prepared IPA metadata.")
        #endif
    }
    public static func signedPromotionCheckRequest(runID:Int64,signature:String,token:String)throws->URLRequest {
        guard runID>0,signature.utf8.count==88,let raw=Data(base64Encoded:signature),raw.count==64,
              raw.base64EncodedString()==signature else{throw WorkerError.invalid("Invalid update signature.")}
        return try dispatchRequest(workflow:"ios.yml",inputs:["promotion_check_run":String(runID),"promotion_check_signature":signature,"release_type":"none","update_readme":"false"],token:token,ref:"release-candidate")
    }
    public static func dispatchSignedPromotionCheck(runID:Int64,signature:String,token:String)async throws->Int64 {
        var request=try signedPromotionCheckRequest(runID:runID,signature:signature,token:token)
        request.setValue("2026-03-10",forHTTPHeaderField:"X-GitHub-Api-Version")
        let s=session()
        defer{s.invalidateAndCancel()}
        let (data,response)=try await s.data(for:request)
        guard (response as? HTTPURLResponse)?.statusCode==200 else{
            throw WorkerError.invalid("Could not confirm the release request. Check GitHub Actions before retrying.")
        }
        return try dispatchedRunID(data)
    }
    public enum PublishingRunState:Equatable,Sendable {
        case queued,running,failed,passed
    }
    public static func publishingRunState(_ data:Data,runID:Int64,live:Bool=false)throws->PublishingRunState {
        struct Run:Decodable {
            struct Repository:Decodable {let full_name:String}
            let id:Int64
            let event:String,path:String,head_branch:String,head_sha:String,status:String,conclusion:String?
            let repository:Repository,head_repository:Repository
            let run_attempt:Int
        }
        guard runID>0,data.count<=4*1024*1024,
              let run=try? JSONDecoder().decode(Run.self,from:data),
              run.id==runID,run.event=="workflow_dispatch",
              (live ? run.run_attempt>0 : run.run_attempt==1),
              (live ? run.head_branch=="main" : ["release-candidate","release/public-candidate"].contains(run.head_branch)),
              [live ? ".github/workflows/promote-public.yml" : ".github/workflows/ios.yml",
               live ? ".github/workflows/promote-public.yml@main" : ".github/workflows/ios.yml@"+run.head_branch].contains(run.path),
              run.head_sha.range(of:#"\A[0-9a-f]{40}\z"#,options:.regularExpression) != nil,
              run.repository.full_name.lowercased()==repo.lowercased(),
              run.head_repository.full_name.lowercased()==repo.lowercased() else {
            throw WorkerError.invalid("Invalid prepared IPA metadata.")
        }
        switch run.status {
        case "queued","requested","waiting","pending":return .queued
        case "in_progress":return .running
        case "completed":return run.conclusion=="success" ? .passed : .failed
        default:throw WorkerError.invalid("Invalid prepared IPA metadata.")
        }
    }
    public static func publishingJobPassed(_ data:Data,name:String)->Bool {
        struct Jobs:Decodable {
            struct Job:Decodable {let name:String;let status:String;let conclusion:String?}
            let total_count:Int
            let jobs:[Job]
        }
        guard data.count<=4*1024*1024,let result=try? JSONDecoder().decode(Jobs.self,from:data),
              result.total_count==result.jobs.count,result.total_count<100 else{return false}
        let matches=result.jobs.filter{$0.name==name}
        return matches.count==1 && matches[0].status=="completed" && matches[0].conclusion=="success"
    }
    public static func publishingRunState(runID:Int64,requiredJob:String,token:String,live:Bool=false)async throws->PublishingRunState {
        guard runID>0,!token.isEmpty,token.utf8.count<=512,token.utf8.allSatisfy({(33...126).contains($0)}),
              (live ? requiredJob=="ipa-release" : ["publishing-preview","publishing-rehearsal","promotion-check"].contains(requiredJob)) else {
            throw WorkerError.invalid("Invalid prepared IPA metadata.")
        }
        let s=session()
        defer{s.invalidateAndCancel()}
        let root="actions/runs/\(runID)"
        let (data,response)=try await s.data(for:apiRequest(root,token:token))
        try check(response,stage:"Prepared IPA")
        let state=try publishingRunState(data,runID:runID,live:live)
        guard state == .passed else{return state}
        let (jobs,jr)=try await s.data(for:apiRequest(root+"/jobs?filter=latest&per_page=100",token:token))
        try check(jr,stage:"Prepared IPA")
        return publishingJobPassed(jobs,name:requiredJob) ? .passed : .failed
    }
    public static func signedPromotionReceipt(_ data:Data,prepared:PreparedPublicUpdate,signature:String,checkRunID:Int64)->SignedPreparedPreflight? {
        struct Receipt:Decodable {
            let schema:Int
            let repository:String,check_run:String,prepared_run:String,source:String,ipa_sha256:String,signature:String,result:String
        }
        guard data.count<=4096,checkRunID>0,checkRunID != prepared.runID,
              signature.utf8.count==88,let raw=Data(base64Encoded:signature),raw.count==64,raw.base64EncodedString()==signature,
              let receipt=try? JSONDecoder().decode(Receipt.self,from:data),
              receipt.schema==1,receipt.repository==repo,receipt.check_run==String(checkRunID),
              receipt.prepared_run==String(prepared.runID),receipt.source==prepared.source,
              receipt.ipa_sha256==prepared.sha256,receipt.signature==signature,
              receipt.result=="signed-read-only-passed" else{return nil}
        return SignedPreparedPreflight(prepared:prepared,signature:signature,checkRunID:checkRunID)
    }
    public static func signedPromotionResult(prepared:PreparedPublicUpdate,signature:String,checkRunID:Int64,token:String)async throws->SignedPreparedPreflight {
        guard try await publishingRunState(runID:checkRunID,requiredJob:"promotion-check",token:token) == .passed else{
            throw WorkerError.invalid("Invalid prepared IPA metadata.")
        }
        let s=session()
        defer{s.invalidateAndCancel()}
        let (data,response)=try await s.data(for:apiRequest("actions/runs/\(checkRunID)/artifacts?per_page=100",token:token))
        try check(response,stage:"Prepared IPA")
        struct Listed:Decodable {let total_count:Int;let artifacts:[Artifacts.Artifact]}
        guard data.count<=4*1024*1024,let list=try? JSONDecoder().decode(Listed.self,from:data),
              list.total_count==list.artifacts.count,list.total_count<100,
              Set(list.artifacts.map(\.name)).count==list.artifacts.count,
              let item=list.artifacts.first(where:{$0.name=="promotion-preflight.json"}),!item.expired,item.id>0,
              item.size_in_bytes>0,item.size_in_bytes<=4096,
              let digest=item.digest,digest.range(of:#"\Asha256:[0-9a-f]{64}\z"#,options:.regularExpression) != nil else{
            throw WorkerError.invalid("Invalid prepared IPA metadata.")
        }
        let url=try await artifactDownloadURL(id:item.id,token:token)
        let (receipt,download)=try await s.data(for:URLRequest(url:url))
        #if canImport(CryptoKit)
        guard (download as? HTTPURLResponse)?.statusCode==200,Int64(receipt.count)==item.size_in_bytes,
              "sha256:"+SHA256.hash(data:receipt).map({String(format:"%02x",$0)}).joined()==digest,
              let result=signedPromotionReceipt(receipt,prepared:prepared,signature:signature,checkRunID:checkRunID) else{
            throw WorkerError.invalid("Invalid prepared IPA metadata.")
        }
        return result
        #else
        throw WorkerError.invalid("Invalid prepared IPA metadata.")
        #endif
    }
    /// Final publishing uses the existing main workflow, never the RC build
    /// workflow. The server independently rechecks the gate and exact digest.
    public static func publicPromotionRequest(_ result:SignedPreparedPreflight,confirmation:String,token:String)throws->URLRequest {
        let prepared=result.prepared
        guard result.matches(prepared,signature:result.signature),confirmation=="PUBLISH "+prepared.sha256 else{
            throw WorkerError.invalid("Invalid prepared IPA metadata.")
        }
        var request=try dispatchRequest(workflow:"promote-public.yml",inputs:[
            "prepared_run":String(prepared.runID),"confirmation":confirmation,"update_signature":result.signature
        ],token:token,ref:"main")
        request.setValue("2026-03-10",forHTTPHeaderField:"X-GitHub-Api-Version")
        return request
    }
    public static func verifyLivePromotionReadiness(_ result:SignedPreparedPreflight,token:String)async throws {
        let prepared=result.prepared
        guard prepared.verifiesWithBundledKeys(signature:result.signature),
              try await preparedUpdate(runID:prepared.runID,token:token)==prepared,
              try await signedPromotionResult(prepared:prepared,signature:result.signature,checkRunID:result.checkRunID,token:token)==result else{
            throw WorkerError.invalid("Invalid prepared IPA metadata.")
        }
        let s=session()
        defer{s.invalidateAndCancel()}
        struct Gate:Decodable {let name:String;let value:String}
        let (gate,gr)=try await s.data(for:apiRequest("actions/variables/ENABLE_PUBLIC_PROMOTION",token:token))
        guard (gr as? HTTPURLResponse)?.statusCode==200,gate.count<=65536,
              let value=try? JSONDecoder().decode(Gate.self,from:gate),
              value.name=="ENABLE_PUBLIC_PROMOTION",value.value=="true" else{
            throw WorkerError.invalid("Live promotion is locked or could not be verified.")
        }
        struct Compare:Decodable {
            struct Commit:Decodable {let sha:String}
            let status:String;let base_commit:Commit
        }
        let (comparison,cr)=try await s.data(for:apiRequest("compare/\(prepared.source)...main?per_page=1",token:token))
        guard (cr as? HTTPURLResponse)?.statusCode==200,comparison.count<=4*1024*1024,
              let result=try? JSONDecoder().decode(Compare.self,from:comparison),
              result.base_commit.sha==prepared.source,["ahead","identical"].contains(result.status) else{
            throw WorkerError.invalid("Prepared source must be contained in main before publication.")
        }
    }
    public static func dispatchPublicPromotion(_ result:SignedPreparedPreflight,confirmation:String,token:String)async throws->Int64 {
        let request=try publicPromotionRequest(result,confirmation:confirmation,token:token)
        let s=session()
        defer{s.invalidateAndCancel()}
        let (data,response)=try await s.data(for:request)
        guard (response as? HTTPURLResponse)?.statusCode==200 else{
            throw WorkerError.invalid("Could not confirm the release request. Check GitHub Actions before retrying.")
        }
        return try dispatchedRunID(data)
    }
    public static func verifyPublishedRelease(_ prepared:PreparedPublicUpdate,signature:String)async throws {
        guard prepared.verifiesWithBundledKeys(signature:signature),
              let file=Bundle.main.url(forResource:"UpdateSigningKeys",withExtension:"txt"),
              let keyData=try? Data(contentsOf:file) else{throw WorkerError.invalid("Invalid prepared IPA metadata.")}
        let keys=AppUpdateCheck.updateSigningKeys(keyData)
        let s=session()
        defer{s.invalidateAndCancel()}
        func load(_ path:String)async throws->Data {
            var request=URLRequest(url:URL(string:"https://api.github.com/repos/\(repo)/\(path)")!,cachePolicy:.reloadIgnoringLocalCacheData)
            request.setValue("application/vnd.github+json",forHTTPHeaderField:"Accept")
            request.setValue("no-cache",forHTTPHeaderField:"Cache-Control")
            let (data,response)=try await s.data(for:request)
            guard (response as? HTTPURLResponse)?.statusCode==200,data.count<=4*1024*1024 else{
                throw WorkerError.invalid("Public release could not be verified.")
            }
            return data
        }
        let release=try await load("releases/tags/"+prepared.tag)
        guard AppUpdateCheck.publishedReleaseMatches(release,prepared:prepared,signature:signature,keys:keys) else{
            throw WorkerError.invalid("Public release could not be verified.")
        }
        struct Ref:Decodable {
            struct Object:Decodable {let type:String;let sha:String}
            let ref:String;let object:Object
        }
        let tag=try JSONDecoder().decode(Ref.self,from:try await load("git/ref/tags/"+prepared.tag))
        guard tag.ref=="refs/tags/"+prepared.tag,tag.object.type=="commit",tag.object.sha==prepared.source else{
            throw WorkerError.invalid("Public release could not be verified.")
        }
    }
    private static func check(_ response:URLResponse,stage:String)throws {
        guard let http=response as? HTTPURLResponse else{throw WorkerError.invalid("Invalid GitHub response.")}
        guard http.statusCode==200 else {
            throw WorkerError.invalid(AppUpdateCheck.failureMessage(status:http.statusCode,stage:stage,rateRemaining:http.value(forHTTPHeaderField:"X-RateLimit-Remaining"),retryAfter:http.value(forHTTPHeaderField:"Retry-After")))
        }
    }
    /// Public artifact readability alone is not developer authorization.
    public static func developerIdentityAllowed(login:String,repositoryMetadata:Data?)->Bool {
        let owner=repo.split(separator:"/").first.map(String.init) ?? ""
        guard !login.isEmpty else{return false}
        if login.lowercased()==owner.lowercased() {return true}
        struct Metadata:Decodable {
            struct Permissions:Decodable {let push:Bool?;let maintain:Bool?;let admin:Bool?}
            let full_name:String
            let permissions:Permissions?
        }
        guard let repositoryMetadata,repositoryMetadata.count<=1024*1024,
              let data=try? JSONDecoder().decode(Metadata.self,from:repositoryMetadata),
              data.full_name.lowercased()==repo.lowercased(),let permissions=data.permissions else{return false}
        return permissions.push==true || permissions.maintain==true || permissions.admin==true
    }
    /// Verify developer identity and Actions read access without dispatching.
    public static func verifyReadAccess(token:String)async throws {
        guard !token.isEmpty,token.utf8.count<=512,token.utf8.allSatisfy({(33...126).contains($0)}) else {
            throw WorkerError.invalid("Add a valid GitHub token.")
        }
        let s=session()
        defer{s.invalidateAndCancel()}
        var identity=apiRequest("actions/artifacts?per_page=1",token:token)
        identity.url=URL(string:"https://api.github.com/user")!
        let (user,response)=try await s.data(for:identity)
        try check(response,stage:"GitHub token verification")
        struct Identity:Decodable {let id:Int64;let login:String}
        guard user.count<=65536 else{throw WorkerError.invalid("GitHub token could not be verified.")}
        let account=try JSONDecoder().decode(Identity.self,from:user)
        guard account.id>0,!account.login.isEmpty else{throw WorkerError.invalid("GitHub token could not be verified.")}
        if !developerIdentityAllowed(login:account.login,repositoryMetadata:nil) {
            var request=apiRequest("",token:token)
            request.url=URL(string:"https://api.github.com/repos/\(repo)")!
            let (metadata,response)=try await s.data(for:request)
            try check(response,stage:"Developer repository access")
            guard developerIdentityAllowed(login:account.login,repositoryMetadata:metadata) else {
                throw WorkerError.invalid("This GitHub account is not authorized for developer tools.")
            }
        }
        let (data,access)=try await s.data(for:apiRequest("actions/artifacts?per_page=1",token:token))
        try check(access,stage:"Actions read access")
        struct ReadResponse:Decodable {let total_count:Int}
        guard data.count<=1024*1024,try JSONDecoder().decode(ReadResponse.self,from:data).total_count>=0 else {
            throw WorkerError.invalid("Actions read access could not be verified.")
        }
    }
    private struct ChangelogRelease:Decodable {
        let tag_name:String
        let draft:Bool
        let prerelease:Bool
        let published_at:String?
        let body:String?
    }
    private struct ChangelogCommit:Decodable {
        struct Commit:Decodable {let message:String}
        let sha:String
        let commit:Commit
    }
    private struct ChangelogComparison:Decodable {
        let status:String
        let total_commits:Int
        let commits:[ChangelogCommit]
    }
    public static func changelogSourceSHA(_ data:Data,version:String,type:PublicReleaseType)throws->String? {
        guard data.count<=4*1024*1024 else{throw WorkerError.invalid("Release history is too large. Enter notes manually.")}
        let releases=try JSONDecoder().decode([ChangelogRelease].self,from:data)
        guard releases.count<100 else{throw WorkerError.invalid("Release history is too large. Enter notes manually.")}
        func marker(_ body:String?)->String? {
            guard let body,let range=body.range(of:"<!-- garlic-source:[a-f0-9]{40} -->",options:.regularExpression) else{return nil}
            return String(body[range].dropFirst("<!-- garlic-source:".count).dropLast(" -->".count))
        }
        if type == .stable,let current=releases.first(where:{$0.tag_name=="v"+version}) {
            guard !current.draft,!current.prerelease else{throw WorkerError.invalid("Existing release requires manual review.")}
            return marker(current.body)
        }
        return releases.filter{!$0.draft && !$0.prerelease && marker($0.body) != nil}
            .max{($0.published_at ?? "") < ($1.published_at ?? "")}.flatMap{marker($0.body)}
    }
    public static func editableChangelog(_ messages:[String])->String {
        let ignored=#"^(docs|ci|chore|merge|test|build)(?:[(: ]|$)|\[skip ci\]"#
        let reviewed:[String:String]=[
            "support native resizing of existing game files in original cow experiment":"Added experimental resizing of original save files.",
            "add verified official volunteer payload transport and receipt policy":"Added official GarlicSaves volunteer worker support.",
            "add volunteer consent ui and protect personal jobs from worker conflicts":"Protected personal save jobs from volunteer worker conflicts.",
            "add dedicated volunteer worker deployment logs":"Added volunteer worker activity logs.",
            "add volunteer configuration draft and consented export":"Improved volunteer worker setup and configuration.",
            "add experimental consent-based volunteer ftp configuration":"Improved volunteer worker setup and configuration.",
            "support first-time volunteer worker setup with generated key":"Improved volunteer worker setup and configuration.",
            "simplify volunteer setup and verify official payload version":"Improved volunteer worker setup and configuration.",
            "add volunteer setup guide and in-app official key page":"Improved volunteer worker setup and configuration.",
            "verify oracle authorization against the server":"Improved GarlicSaves authorization checks.",
            "hide redundant oracle authorization status":"Simplified GarlicSaves authorization status.",
            "add validated volunteer configuration text editor":"Improved volunteer worker setup and configuration.",
            "restore default supporter card for unauthorized accounts":"Fixed supporter card display.",
            "fix save grouping":"Fixed save grouping.",
        ]
        var lines=[String](),seen=Set<String>()
        for message in messages {
            let parts=message.split(omittingEmptySubsequences:false,whereSeparator:{$0.isNewline})
            var first=(parts.first.map(String.init) ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
            guard !first.isEmpty,first.range(of:ignored,options:[.regularExpression,.caseInsensitive]) == nil else{continue}
            first=first.replacingOccurrences(of:#"^(?:feat|fix|perf|refactor)(?:\([^)]*\))?:\s*"#,with:"",options:[.regularExpression,.caseInsensitive])
            // Explicit maintainer-written Release-note: trailers or reviewed
            // user-facing summaries only. Never publish raw commit subjects.
            var candidates=parts.dropFirst().compactMap { part -> String? in
                let line=part.trimmingCharacters(in:.whitespacesAndNewlines)
                guard line.lowercased().hasPrefix("release-note:") else{return nil}
                return String(line.dropFirst("Release-note:".count)).trimmingCharacters(in:.whitespacesAndNewlines)
            }
            if candidates.isEmpty,let note=reviewed[first.lowercased()] {candidates=[note]}
            for note in candidates {
                guard !note.isEmpty,note.unicodeScalars.count<=120,!note.contains("<!--"),!note.contains("-->") else{continue}
                let key=note.trimmingCharacters(in:CharacterSet(charactersIn:".")).lowercased()
                guard seen.insert(key).inserted else{continue}
                let line="- "+note
                guard (lines+[line]).joined(separator:"\n").utf8.count<=4000 else{break}
                lines.append(line)
                if lines.count==6 {return lines.joined(separator:"\n")}
            }
        }
        return lines.isEmpty ? "- No user-facing changes recorded." : lines.joined(separator:"\n")
    }
    public static func generateChangelog(version:String,type:PublicReleaseType,token:String)async throws->String {
        guard let parsed=AppBuildVersion(version:version,build:108),parsed.version==version,version.utf8.count<=29,
              !token.isEmpty,token.utf8.count<=512,token.utf8.allSatisfy({(33...126).contains($0)}) else {
            throw WorkerError.invalid("Enter a valid version and GitHub token.")
        }
        let s=session()
        defer{s.invalidateAndCancel()}
        func load(_ path:String)async throws->Data {
            let (data,response)=try await s.data(for:apiRequest(path,token:token))
            try check(response,stage:"Changelog")
            guard data.count<=4*1024*1024 else{throw WorkerError.invalid("Release history is too large. Enter notes manually.")}
            return data
        }
        let releaseData=try await load("releases?per_page=100")
        let previous=try changelogSourceSHA(releaseData,version:version,type:type)
        let recentData=try await load("commits?sha=release-candidate&per_page=20")
        let recent=try JSONDecoder().decode([ChangelogCommit].self,from:recentData)
        guard let head=recent.first?.sha,head.range(of:"^[a-f0-9]{40}$",options:.regularExpression) != nil else {
            throw WorkerError.invalid("Could not identify the candidate source commit.")
        }
        let commits:[ChangelogCommit]
        if let previous {
            let data=try await load("compare/\(previous)...\(head)")
            let comparison=try JSONDecoder().decode(ChangelogComparison.self,from:data)
            guard ["ahead","identical"].contains(comparison.status),comparison.total_commits<=comparison.commits.count else {
                throw WorkerError.invalid("Incomplete or divergent commit comparison. Enter notes manually.")
            }
            commits=comparison.commits
        } else {commits=recent}
        return editableChangelog(commits.map{$0.commit.message})
    }
    public static func runsPath(channel:ActionsBuildChannel)->String {
        switch channel {
        case .main:return "actions/runs?branch=developer&per_page=30"
        // GitHub can omit newly completed runs from combined event/status queries.
        // Fetch the branch listing and enforce eligibility locally instead.
        case .candidate:return "actions/runs?branch=release-candidate"
        }
    }
    private static func eligibleRuns(_ data:Data,channel:ActionsBuildChannel)throws->[Runs.Run] {
        guard data.count<=4*1024*1024 else{throw WorkerError.invalid("Actions response too large.")}
        let runs=try JSONDecoder().decode(Runs.self,from:data)
        return runs.workflow_runs.filter { run in
            guard run.id>0,run.head_branch==(channel == .main ? "developer" : channel.rawValue),run.conclusion=="success",
                  run.head_repository?.full_name.lowercased()==repo.lowercased(),
                  run.head_sha.range(of:"^[0-9a-f]{40}$",options:.regularExpression) != nil else{return false}
            // Repository-wide discovery accepts only automatic builds of the selected branch.
            return run.event=="push" && run.path==".github/workflows/ios.yml" && (run.run_number ?? 0)>0
        }.sorted {
            let first=$0.run_number ?? 0,second=$1.run_number ?? 0
            return first==second ? $0.id>$1.id : first>second
        }
    }
    static func eligibleRunIDs(_ data:Data,channel:ActionsBuildChannel)throws->[Int64] {
        try eligibleRuns(data,channel:channel).map(\.id)
    }
    public static func latest(token:String,channel:ActionsBuildChannel = .main)async throws->AvailableAppBuild? {
        let s=session()
        defer{s.invalidateAndCancel()}
        let (data,response)=try await s.data(for:apiRequest(runsPath(channel:channel),token:token))
        try check(response,stage:"Actions runs")
        for run in try eligibleRuns(data,channel:channel) {
            try Task.checkCancellation()
            let (artifacts,ar)=try await s.data(for:apiRequest("actions/runs/\(run.id)/artifacts?per_page=20",token:token))
            try check(ar,stage:"Actions artifacts")
            // The repository is public. Read the exact successful commit's version without sending the token.
            let url=URL(string:"https://raw.githubusercontent.com/\(repo)/\(run.head_sha)/project.yml")!
            var projectRequest=URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData)
            projectRequest.setValue("no-cache",forHTTPHeaderField:"Cache-Control")
            let (project,pr)=try await s.data(for:projectRequest)
            guard (pr as? HTTPURLResponse)?.statusCode==200,let version=versionFromProject(project,runNumber:run.run_number) else{continue}
            if let build=try artifactBuild(artifacts,version:version,run:run.id) {return build}
        }
        return nil
    }
    public static func validatedStorageURL(_ location:String)throws->URL {
        guard let url=URL(string:location),url.scheme=="https",let host=url.host?.lowercased(),
              (host.hasSuffix(".blob.core.windows.net") || host.hasSuffix(".actions.githubusercontent.com") || host=="objects.githubusercontent.com"),
              url.user==nil,url.password==nil,url.fragment==nil,url.port==nil || url.port==443 else {
            throw WorkerError.invalid("Unsupported GitHub Actions storage address.")
        }
        return url
    }
    public static func rawIPAURL(build:AvailableAppBuild,token:String)async throws->URL {
        guard build.isActionsArtifact,let id=build.rawIPAArtifactID,id>0,id != build.artifactID,!token.isEmpty else {
            throw WorkerError.invalid("This Actions build has no raw IPA. Use Download IPA instead.")
        }
        // GitHub's download endpoint also returns the raw file for v7
        // archive:false artifacts. The bearer token stays on api.github.com.
        return try await artifactDownloadURL(id:id,token:token)
    }
    public static func archiveURL(build:AvailableAppBuild,token:String)async throws->URL {
        guard build.isActionsArtifact,build.artifactID>0,!token.isEmpty else{throw WorkerError.invalid("Add an Actions read-only token first.")}
        return try await artifactDownloadURL(id:build.artifactID,token:token)
    }
    private static func artifactDownloadURL(id:Int64,token:String)async throws->URL {
        let s=session()
        defer{s.invalidateAndCancel()}
        let (_,response)=try await s.data(for:apiRequest("actions/artifacts/\(id)/zip",token:token))
        guard let http=response as? HTTPURLResponse else{throw WorkerError.invalid("Invalid GitHub response.")}
        guard http.statusCode==302,let location=http.value(forHTTPHeaderField:"Location") else {
            throw WorkerError.invalid(AppUpdateCheck.failureMessage(status:http.statusCode,stage:"Actions download",rateRemaining:http.value(forHTTPHeaderField:"X-RateLimit-Remaining"),retryAfter:http.value(forHTTPHeaderField:"Retry-After")))
        }
        return try validatedStorageURL(location)
    }
}
