import Foundation
import XCTest
@testable import GarlicCore

final class PublicUpdateTests:XCTestCase {
    #if canImport(CryptoKit)
    func testPublicBuildRequiresSignatureForExactMetadata()throws {
        // Matches the OpenSSL fixture in test_UpdateSigning.py.
        let encodedKey="MCowBQYDK2VwAyEAqpvzkqhIrvOXNwhSNGJiwNsWH4sRsUiZTRLMfq2XLuU="
        let signature="pDLKax/ZqELCA9vaM2V1Dlw7rszYAWp8MpdEiYdZEBJlhshMGlnnCgbfvTJbtJhGn0kG8KxgIRVfQTcgzm0vBg=="
        let keys=AppUpdateCheck.updateSigningKeys(Data((encodedKey+"\n").utf8))
        XCTAssertEqual(keys.count,1)
        XCTAssertTrue(AppUpdateCheck.updateSigningKeys(Data((encodedKey+"\n"+encodedKey).utf8)).isEmpty)
        let source="<!-- garlic-source:\(String(repeating:"b",count:40)) -->"
        let marker="<!-- garlic-update-signature:\(signature) -->"
        let name="GarlicTransfer-iOS-0.4.23.ipa"
        let digest="sha256:"+String(repeating:"a",count:64)
        func release(tag:String="v0.4.23",body:String?=nil,build:Int=503,run:Int=42,size:Int=1024,hash:String?=nil)->[String:Any] {
            ["tag_name":tag,"draft":false,"body":body ?? source+"\n"+marker,"assets":[
                ["id":1,"name":name,"state":"uploaded","size":size,"digest":hash ?? digest],
                ["id":2,"name":name+".sha256","state":"uploaded","size":96,"label":"SHA-256 checksum (build \(build), run \(run))"]]]
        }
        func parse(_ rows:[[String:Any]],pins:[Data]?=nil)throws->AvailableAppBuild? {
            try AppUpdateCheck.latestPublicBuild(JSONSerialization.data(withJSONObject:rows),trustedSigningKeys:pins ?? keys)
        }
        XCTAssertEqual(try parse([release()])?.version.build,503)
        let fields=["garlictransfer-ios-update-v1","jxz4y/GarlicTransfer-iOS","dev.garlictransfer.ios","v0.4.23","0.4.23","503","42",String(repeating:"b",count:40),name,"1024",String(repeating:"a",count:64)]
        let prepared=try XCTUnwrap(PreparedPublicUpdate.parse(Data((fields.joined(separator:"\n")+"\n").utf8)))
        XCTAssertTrue(AppUpdateCheck.publishedReleaseMatches(try JSONSerialization.data(withJSONObject:release()),prepared:prepared,signature:signature,keys:keys))
        XCTAssertFalse(AppUpdateCheck.publishedReleaseMatches(try JSONSerialization.data(withJSONObject:release(run:43)),prepared:prepared,signature:signature,keys:keys))
        var draft=release();draft["draft"]=true
        XCTAssertFalse(AppUpdateCheck.publishedReleaseMatches(try JSONSerialization.data(withJSONObject:draft),prepared:prepared,signature:signature,keys:keys))
        XCTAssertFalse(AppUpdateCheck.publishedReleaseMatches(try JSONSerialization.data(withJSONObject:release()),prepared:prepared,signature:"wrong",keys:keys))
        XCTAssertNil(try parse([release()],pins:[]))
        XCTAssertNil(try parse([release()],pins:[Data(repeating:0,count:32)]))
        XCTAssertEqual(try parse([release(build:504),release()])?.version.build,503)
        for changed in [release(body:source),release(body:source+"\n"+marker+"\n"+marker),
                        release(body:source.replacingOccurrences(of:"b",with:"c")+"\n"+marker),
                        release(build:504),release(run:43),release(size:1025),
                        release(hash:"sha256:"+String(repeating:"c",count:64)),
                        release(tag:"v0.4.23\n"),release(tag:"ios-build-42-b503")] {
            XCTAssertNil(try parse([changed]))
        }
    }
    #endif

    func testEditableChangelogFiltersAndBounds() {
        let notes=ActionsUpdateCheck.editableChangelog(["Fix save grouping\nDetails","ci: update cache","Docs: notes","Merge branch","Build package","Trigger candidate build","Keep me [skip ci]","Added support"])
        XCTAssertEqual(notes,"- Fixed save grouping.")
        XCTAssertEqual(ActionsUpdateCheck.editableChangelog(["ci: only","Unreviewed internal change"]),"- No user-facing changes recorded.")
        let long=ActionsUpdateCheck.editableChangelog(["Feature\nRelease-note: "+String(repeating:"😀",count:1500)])
        XCTAssertEqual(long,"- No user-facing changes recorded.")
        XCTAssertEqual(ActionsUpdateCheck.editableChangelog(["Fix\nRelease-note: <!-- hidden -->"]),"- No user-facing changes recorded.")
    }
    func testShortPublicChangelog() {
        let messages=[
            "Support native resizing of existing game files in original CoW experiment",
            "Require resize-capable experimental helper and update iOS encryption guidance",
            "Add volunteer configuration draft and consented export",
            "Simplify volunteer setup and verify official payload version",
            "Repair candidate routing and reconcile successful promotion reruns",
            "Omit build number from public release titles",
            "ci: internal\nRelease-note: Not a public change.",
            "Internal transport implementation\nRelease-note: Improved PS5 connection reliability.",
            "Another commit\nRelease-note: Improved PS5 connection reliability."
        ]
        XCTAssertEqual(ActionsUpdateCheck.editableChangelog(messages),"- Added experimental resizing of original save files.\n- Improved volunteer worker setup and configuration.\n- Improved PS5 connection reliability.")
        XCTAssertEqual(ActionsUpdateCheck.editableChangelog((0..<12).map{"Feature \($0)\nRelease-note: User change \($0)."}).split(separator:"\n").count,6)
    }
    func testChangelogSourceSelection()throws {
        let old=String(repeating:"a",count:40),current=String(repeating:"b",count:40)
        let rows:[[String:Any]]=[
            ["tag_name":"v0.4.22","draft":false,"prerelease":false,"published_at":"2026-11-30T10:00:00Z","body":"<!-- garlic-source:\(old) -->"],
            ["tag_name":"v0.4.23","draft":false,"prerelease":false,"published_at":"2026-12-01T10:00:00Z","body":"<!-- garlic-source:\(current) -->"],
            ["tag_name":"v0.4.24","draft":true,"prerelease":false,"published_at":"2026-12-02T10:00:00Z","body":"<!-- garlic-source:\(old) -->"]
        ]
        let data=try JSONSerialization.data(withJSONObject:rows)
        XCTAssertEqual(try ActionsUpdateCheck.changelogSourceSHA(data,version:"0.4.22",type:.stable),old)
        XCTAssertEqual(try ActionsUpdateCheck.changelogSourceSHA(data,version:"0.4.25",type:.stable),current)
        XCTAssertEqual(try ActionsUpdateCheck.changelogSourceSHA(data,version:"0.4.23",type:.prerelease),current)
        XCTAssertNil(try ActionsUpdateCheck.changelogSourceSHA(Data("[]".utf8),version:"0.4.23",type:.stable))
    }
    func testDeveloperIdentityAuthorization()throws {
        XCTAssertTrue(ActionsUpdateCheck.developerIdentityAllowed(login:"JXZ4Y",repositoryMetadata:nil))
        XCTAssertFalse(ActionsUpdateCheck.developerIdentityAllowed(login:"random-user",repositoryMetadata:nil))
        XCTAssertFalse(ActionsUpdateCheck.developerIdentityAllowed(login:"",repositoryMetadata:nil))
        func metadata(_ permissions:[String:Bool],repo:String="jxz4y/GarlicTransfer-iOS")throws->Data {
            try JSONSerialization.data(withJSONObject:["full_name":repo,"permissions":permissions])
        }
        for role in ["push","maintain","admin"] {
            XCTAssertTrue(ActionsUpdateCheck.developerIdentityAllowed(login:"collaborator",repositoryMetadata:try metadata([role:true])))
        }
        XCTAssertFalse(ActionsUpdateCheck.developerIdentityAllowed(login:"reader",repositoryMetadata:try metadata(["pull":true,"push":false])))
        XCTAssertFalse(ActionsUpdateCheck.developerIdentityAllowed(login:"collaborator",repositoryMetadata:try metadata(["push":true],repo:"someone/other")))
        XCTAssertFalse(ActionsUpdateCheck.developerIdentityAllowed(login:"random-user",repositoryMetadata:Data("{}".utf8)))
    }
    func testPublicReleaseSelection()throws {
        let digest="sha256:"+String(repeating:"a",count:64)
        func release(_ build:Int,_ run:Int,_ draft:Bool=false,_ hash:String?=nil)->[String:Any] {
            ["tag_name":"ios-build-\(run)","draft":draft,"assets":[["id":run,"name":"GarlicTransfer-iOS-prototype-unsigned-v0.4.94-b\(build).ipa","state":"uploaded","digest":hash ?? digest,"size":1024]]]
        }
        let data=try JSONSerialization.data(withJSONObject:[release(104,1),release(105,2),release(106,3,true),release(107,4,false,"invalid")])
        let result=try XCTUnwrap(AppUpdateCheck.latestPublicBuild(data))
        XCTAssertEqual(result.version.build,105)
        XCTAssertEqual(result.runID,2)
        XCTAssertEqual(result.downloadURL.host,"github.com")
        XCTAssertEqual(result.digest,digest)
        XCTAssertNil(try AppUpdateCheck.latestPublicBuild(JSONSerialization.data(withJSONObject:[release(104,1)])))
    }
    func testVersionOnlyIPAWithBuildInTag()throws {
        let digest="sha256:"+String(repeating:"b",count:64)
        func release(_ tag:String,_ name:String)->[String:Any] {
            ["tag_name":tag,"draft":false,"assets":[["id":1,"name":name,"state":"uploaded","digest":digest,"size":1024]]]
        }
        let data=try JSONSerialization.data(withJSONObject:[
            release("ios-build-1","GarlicTransfer-iOS-prototype-unsigned-v0.4.96-b107.ipa"),
            release("ios-build-2-b108","GarlicTransfer-iOS-0.4.97.ipa"),
            release("ios-build-3-b109","GarlicTransfer-iOS-0.4.97.ipa"),
            release("ios-build-4","GarlicTransfer-iOS-9.9.9.ipa"),
            release("ios-build-5-b110","GarlicTransfer-iOS-09.9.9.ipa"),
            release("ios-build-6-b0109","GarlicTransfer-iOS-9.9.9.ipa"),
            release("ios-build-7-b110","GarlicTransfer-iOS-9.9.9.ipa.sha256")
        ])
        let result=try XCTUnwrap(AppUpdateCheck.latestPublicBuild(data))
        XCTAssertEqual(result.version,AppBuildVersion(version:"0.4.97",build:109))
        XCTAssertEqual(result.assetName,"GarlicTransfer-iOS-0.4.97.ipa")
        XCTAssertEqual(result.tag,"ios-build-3-b109")
        XCTAssertEqual(result.downloadURL.path,"/jxz4y/GarlicTransfer-iOS/releases/download/ios-build-3-b109/GarlicTransfer-iOS-0.4.97.ipa")
    }
    func testPublicUpdateNoticeOnlyForNewStableRelease()throws {
        let installed=try XCTUnwrap(AppBuildVersion(version:"0.4.23",build:503))
        let next=try XCTUnwrap(AppBuildVersion(version:"0.4.24",build:510))
        func build(_ version:AppBuildVersion,pre:Bool=false,actions:Bool=false,tag:String="v0.4.24")->AvailableAppBuild {
            AvailableAppBuild(version:version,runID:1,artifactID:2,digest:nil,size:1,assetName:version.ipaFilename,tag:tag,isPrerelease:pre,isActionsArtifact:actions)
        }
        let release=build(next)
        let notice=try XCTUnwrap(PublicUpdateNotice.make(installed:installed,latest:release,lastShown:""))
        XCTAssertEqual(notice.id,"0.4.24:510")
        XCTAssertNil(PublicUpdateNotice.make(installed:installed,latest:release,lastShown:notice.id))
        XCTAssertNotNil(PublicUpdateNotice.make(installed:installed,latest:release,lastShown:"0.4.23:503"))
        XCTAssertNil(PublicUpdateNotice.make(installed:next,latest:release,lastShown:""))
        XCTAssertNil(PublicUpdateNotice.make(installed:installed,latest:build(next,pre:true),lastShown:""))
        XCTAssertNil(PublicUpdateNotice.make(installed:installed,latest:build(next,actions:true),lastShown:""))
        XCTAssertNil(PublicUpdateNotice.make(installed:installed,latest:build(next,tag:"ios-build-1"),lastShown:""))
        XCTAssertNil(PublicUpdateNotice.make(installed:installed,latest:nil,lastShown:""))
    }
    func testInstalledReleaseStatus()throws {
        let digest="sha256:"+String(repeating:"a",count:64)
        func release(_ name:String,_ pre:Bool,_ run:Int)->[String:Any] {
            ["tag_name":"ios-build-\(run)-b109","name":name,"draft":false,"prerelease":pre,"assets":[["id":run,"name":"GarlicTransfer-iOS-0.4.98.ipa","state":"uploaded","digest":digest,"size":1024]]]
        }
        func parse(_ releases:[[String:Any]])throws->AvailableAppBuild {
            try XCTUnwrap(AppUpdateCheck.latestPublicBuild(JSONSerialization.data(withJSONObject:releases)))
        }
        let alpha=try parse([release("Alpha build",false,1)])
        let beta=try parse([release("Beta build",false,2)])
        let flagged=try parse([release("Development build",true,3)])
        let stable=try parse([release("Stable",false,4)])
        let old=AppBuildVersion(version:"0.4.97",build:108)
        let next=AppBuildVersion(version:"0.4.99",build:110)
        XCTAssertTrue(alpha.isPrerelease)
        XCTAssertTrue(beta.isPrerelease)
        XCTAssertTrue(flagged.isPrerelease)
        XCTAssertFalse(stable.isPrerelease)
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:old,latest:alpha),.outdated)
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:alpha.version,latest:alpha),.prerelease)
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:stable.version,latest:stable),.current)
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:next,latest:stable),.newerUnpublished)
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:old,latest:nil),.unknown)
        XCTAssertFalse(try parse([release("Stable",false,4),release("Beta",true,5)]).isPrerelease)
    }

    func testCleanVersionTagsAndLegacyCompatibility()throws {
        let digest="sha256:"+String(repeating:"a",count:64)
        func release(_ tag:String,_ version:String,_ build:Int,_ run:Int,_ pre:Bool=false,_ draft:Bool=false,_ label:String?=nil)->[String:Any] {
            let name="GarlicTransfer-iOS-\(version).ipa"
            return ["tag_name":tag,"name":"Edited release title","draft":draft,"prerelease":pre,"assets":[
                ["id":run,"name":name,"state":"uploaded","digest":digest,"size":1024],
                ["id":run+1000,"name":name+".sha256","state":"uploaded","size":96,"label":label ?? "SHA-256 checksum (build \(build), run \(run))"]
            ]]
        }
        func parse(_ values:[[String:Any]])throws->AvailableAppBuild? {
            try AppUpdateCheck.latestPublicBuild(JSONSerialization.data(withJSONObject:values))
        }
        let legacy=release("ios-build-50-b111","0.4.100",111,50,true)
        let beta=release("v0.4.23-beta.1","0.4.23",120,60,true)
        let stable=release("v0.4.23","0.4.23",121,61)
        XCTAssertEqual(try parse([legacy])?.version.build,111)
        XCTAssertEqual(try parse([legacy,beta])?.tag,"v0.4.23-beta.1")
        XCTAssertTrue(try XCTUnwrap(parse([beta])).isPrerelease)
        XCTAssertEqual(try parse([beta,stable,legacy])?.version.build,121)
        XCTAssertEqual(try parse([stable])?.runID,61)
        XCTAssertEqual(try parse([stable])?.downloadURL.path,"/jxz4y/GarlicTransfer-iOS/releases/download/v0.4.23/GarlicTransfer-iOS-0.4.23.ipa")
        XCTAssertFalse(try XCTUnwrap(parse([stable])).isPrerelease)
        XCTAssertEqual(try parse([legacy,stable])?.tag,"v0.4.23")
        XCTAssertEqual(try parse([stable,legacy])?.tag,"v0.4.23")
        let later=release("v0.4.24","0.4.24",123,70)
        XCTAssertEqual(try parse([legacy,later,stable])?.tag,"v0.4.24")
        let invalid=release("v0.4.24","0.4.24",123,70,false,false,"bad")
        XCTAssertEqual(try parse([legacy,invalid])?.tag,"ios-build-50-b111")
        let installed=try XCTUnwrap(parse([stable])).version
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:installed,latest:try parse([legacy,stable])),.current)
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:installed,latest:try parse([legacy,later,stable])),.outdated)
        XCTAssertNil(try parse([
            release("v0.4.24","0.4.23",122,62),
            release("v0.4.23-beta.2","0.4.23",122,63,false),
            release("v0.4.23","0.4.23",122,64,true),
            release("v00.4.23","0.4.23",122,65),
            release("v0.4.23-beta.0","0.4.23",122,66,true),
            release("v0.4.23","0.4.23",122,67,false,true),
            release("v0.4.23","0.4.23",122,68,false,false,"bad"),
            release("v0.4.23","0.4.23",107,69)
        ]))
        var missing=stable
        missing["assets"]=(stable["assets"] as! [[String:Any]]).prefix(1).map{$0}
        XCTAssertNil(try parse([missing]))
    }

    func testMultipleBuildsUnderOneVersionTag()throws {
        let digest="sha256:"+String(repeating:"a",count:64)
        func pair(_ build:Int,_ id:Int)->[[String:Any]] {
            let name="GarlicTransfer-iOS-0.4.23-b\(build).ipa"
            return [["id":id,"name":name,"state":"uploaded","size":1024,"digest":digest],
                    ["id":id+1000,"name":name+".sha256","state":"uploaded","size":96,"label":"SHA-256 checksum (build \(build), run \(id))"]]
        }
        let assets=pair(367,1)+pair(369,2)+[["id":3,"name":"GarlicTransfer-iOS-0.4.23-b370.ipa","state":"uploaded","size":1024,"digest":digest]]
        let data=try JSONSerialization.data(withJSONObject:[["tag_name":"v0.4.23","draft":false,"prerelease":false,"assets":assets]])
        let result=try XCTUnwrap(AppUpdateCheck.latestPublicBuild(data))
        XCTAssertEqual(result.version.build,369)
        XCTAssertEqual(result.assetName,"GarlicTransfer-iOS-0.4.23-b369.ipa")
        XCTAssertTrue(result.isNewer(than:try XCTUnwrap(AppBuildVersion(version:"0.4.23",build:367))))
    }
    func testPreparedSigningMetadataAndReadOnlyDispatch()throws {
        let fields=["garlictransfer-ios-update-v1","jxz4y/GarlicTransfer-iOS","dev.garlictransfer.ios","v0.4.23","0.4.23","503","42",String(repeating:"b",count:40),"GarlicTransfer-iOS-0.4.23.ipa","1024",String(repeating:"a",count:64)]
        let data=Data((fields.joined(separator:"\n")+"\n").utf8)
        let prepared=try XCTUnwrap(PreparedPublicUpdate.parse(data))
        XCTAssertEqual(prepared.metadata,data)
        XCTAssertEqual(prepared.runID,42)
        XCTAssertEqual(prepared.version.build,503)
        let signature="pDLKax/ZqELCA9vaM2V1Dlw7rszYAWp8MpdEiYdZEBJlhshMGlnnCgbfvTJbtJhGn0kG8KxgIRVfQTcgzm0vBg=="
        #if canImport(CryptoKit)
        let keys=AppUpdateCheck.updateSigningKeys(Data("MCowBQYDK2VwAyEAqpvzkqhIrvOXNwhSNGJiwNsWH4sRsUiZTRLMfq2XLuU=\n".utf8))
        XCTAssertTrue(prepared.verifies(signature:signature,keys:keys))
        XCTAssertFalse(prepared.verifies(signature:signature,keys:[]))
        var changed=fields;changed[5]="504"
        let other=try XCTUnwrap(PreparedPublicUpdate.parse(Data((changed.joined(separator:"\n")+"\n").utf8)))
        XCTAssertFalse(other.verifies(signature:signature,keys:keys))
        #endif
        XCTAssertNil(PreparedPublicUpdate.parse(Data(data.dropLast())))
        for (index,value) in [(1,"other/repo"),(2,"other.bundle"),(6,"0"),(8,"../file.ipa"),(10,"bad")] {
            var changed=fields;changed[index]=value
            XCTAssertNil(PreparedPublicUpdate.parse(Data((changed.joined(separator:"\n")+"\n").utf8)))
        }
        let request=try ActionsUpdateCheck.signedPromotionCheckRequest(runID:42,signature:signature,token:"synthetic-token")
        let body=try XCTUnwrap(JSONSerialization.jsonObject(with:try XCTUnwrap(request.httpBody)) as? [String:Any])
        XCTAssertEqual(body["ref"] as? String,"release-candidate")
        let inputs=try XCTUnwrap(body["inputs"] as? [String:String])
        XCTAssertEqual(inputs["promotion_check_run"],"42")
        XCTAssertEqual(inputs["promotion_check_signature"],signature)
        XCTAssertEqual(inputs["release_type"],"none")
        XCTAssertNil(inputs["confirmation"])
        XCTAssertThrowsError(try ActionsUpdateCheck.signedPromotionCheckRequest(runID:42,signature:"bad",token:"synthetic-token"))
    }
    func testDispatchReceiptAndExactWorkflowIdentity()throws {
        let receipt=["workflow_run_id":51,"run_url":"https://api.github.com/repos/jxz4y/GarlicTransfer-iOS/actions/runs/51","html_url":"https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/51"] as [String:Any]
        func json(_ object:Any)throws->Data {try JSONSerialization.data(withJSONObject:object)}
        XCTAssertEqual(try ActionsUpdateCheck.dispatchedRunID(json(receipt)),51)
        for (key,value) in [("workflow_run_id",0 as Any),("html_url","https://github.com/other/repo/actions/runs/51"),("run_url","https://api.github.com/repos/jxz4y/GarlicTransfer-iOS/actions/runs/52")] {
            var changed=receipt;changed[key]=value
            XCTAssertThrowsError(try ActionsUpdateCheck.dispatchedRunID(json(changed)))
        }
        var run:[String:Any]=["id":51,"event":"workflow_dispatch","path":".github/workflows/ios.yml","head_branch":"release-candidate","head_sha":String(repeating:"a",count:40),"run_attempt":1,"status":"queued","repository":["full_name":"jxz4y/GarlicTransfer-iOS"],"head_repository":["full_name":"jxz4y/GarlicTransfer-iOS"]]
        XCTAssertEqual(try ActionsUpdateCheck.publishingRunState(json(run),runID:51),.queued)
        run["status"]="in_progress"
        XCTAssertEqual(try ActionsUpdateCheck.publishingRunState(json(run),runID:51),.running)
        run["status"]="completed";run["conclusion"]="success"
        XCTAssertEqual(try ActionsUpdateCheck.publishingRunState(json(run),runID:51),.passed)
        for (key,value) in [("id",52 as Any),("event","push"),("head_branch","main"),("run_attempt",2),("path",".github/workflows/other.yml")] {
            var changed=run;changed[key]=value
            XCTAssertThrowsError(try ActionsUpdateCheck.publishingRunState(json(changed),runID:51))
        }
        run["path"]=".github/workflows/promote-public.yml@main";run["head_branch"]="main"
        XCTAssertEqual(try ActionsUpdateCheck.publishingRunState(json(run),runID:51,live:true),.passed)
        XCTAssertThrowsError(try ActionsUpdateCheck.publishingRunState(json(run),runID:51))
        run["run_attempt"]=2
        XCTAssertEqual(try ActionsUpdateCheck.publishingRunState(json(run),runID:51,live:true),.passed)
        run["run_attempt"]=0
        XCTAssertThrowsError(try ActionsUpdateCheck.publishingRunState(json(run),runID:51,live:true))
        run["run_attempt"]=1;run["head_branch"]="release/public-candidate";run["path"]=".github/workflows/ios.yml@release/public-candidate"
        XCTAssertEqual(try ActionsUpdateCheck.publishingRunState(json(run),runID:51),.passed)
        run["path"]=".github/workflows/ios.yml@release-candidate"
        XCTAssertThrowsError(try ActionsUpdateCheck.publishingRunState(json(run),runID:51))
        let job=["name":"ipa-release","status":"completed","conclusion":"success"]
        XCTAssertTrue(ActionsUpdateCheck.publishingJobPassed(try json(["total_count":1,"jobs":[job]]),name:"ipa-release"))
        XCTAssertFalse(ActionsUpdateCheck.publishingJobPassed(try json(["total_count":2,"jobs":[job,job]]),name:"ipa-release"))
        XCTAssertFalse(ActionsUpdateCheck.publishingJobPassed(try json(["total_count":1,"jobs":[["name":"ipa-release","status":"completed","conclusion":"skipped"]]]),name:"ipa-release"))
    }

    func testSignedPromotionReceiptAndConfirmationAreExact()throws {
        let fields=["garlictransfer-ios-update-v1","jxz4y/GarlicTransfer-iOS","dev.garlictransfer.ios","v0.4.23","0.4.23","503","42",String(repeating:"b",count:40),"GarlicTransfer-iOS-0.4.23.ipa","1024",String(repeating:"a",count:64)]
        let prepared=try XCTUnwrap(PreparedPublicUpdate.parse(Data((fields.joined(separator:"\n")+"\n").utf8)))
        let signature="pDLKax/ZqELCA9vaM2V1Dlw7rszYAWp8MpdEiYdZEBJlhshMGlnnCgbfvTJbtJhGn0kG8KxgIRVfQTcgzm0vBg=="
        let receipt:[String:Any]=["schema":1,"repository":"jxz4y/GarlicTransfer-iOS","check_run":"51","prepared_run":"42","source":prepared.source,"ipa_sha256":prepared.sha256,"signature":signature,"result":"signed-read-only-passed"]
        func parse(_ row:[String:Any])throws->SignedPreparedPreflight? {
            ActionsUpdateCheck.signedPromotionReceipt(try JSONSerialization.data(withJSONObject:row),prepared:prepared,signature:signature,checkRunID:51)
        }
        let verified=try XCTUnwrap(parse(receipt))
        XCTAssertTrue(verified.matches(prepared,signature:signature))
        XCTAssertFalse(verified.matches(prepared,signature:"changed"))
        for (key,value) in [("schema",2 as Any),("repository","other/repo"),("check_run","52"),("prepared_run","43"),("source",String(repeating:"c",count:40)),("ipa_sha256",String(repeating:"b",count:64)),("signature","other"),("result","unsigned")] {
            var changed=receipt;changed[key]=value
            XCTAssertNil(try parse(changed))
        }
        let request=try ActionsUpdateCheck.publicPromotionRequest(verified,confirmation:"PUBLISH "+prepared.sha256,token:"synthetic-token")
        XCTAssertEqual(request.value(forHTTPHeaderField:"X-GitHub-Api-Version"),"2026-03-10")
        XCTAssertTrue(request.url?.path.hasSuffix("/promote-public.yml/dispatches")==true)
        let body=try XCTUnwrap(JSONSerialization.jsonObject(with:try XCTUnwrap(request.httpBody)) as? [String:Any])
        XCTAssertEqual(body["ref"] as? String,"main")
        let inputs=try XCTUnwrap(body["inputs"] as? [String:String])
        XCTAssertEqual(inputs,["prepared_run":"42","confirmation":"PUBLISH "+prepared.sha256,"update_signature":signature])
        XCTAssertThrowsError(try ActionsUpdateCheck.publicPromotionRequest(verified,confirmation:"PUBLISH "+String(repeating:"b",count:64),token:"synthetic-token"))
        XCTAssertThrowsError(try ActionsUpdateCheck.publicPromotionRequest(verified,confirmation:"publish "+prepared.sha256,token:"synthetic-token"))
    }

    func testPublicPublishingPreviewRequest()throws {
        let draft=try XCTUnwrap(PublicPublishingDraft(version:"0.4.23",build:"369",notes:"Fixed queue display",updateREADME:true))
        let request=try ActionsUpdateCheck.publicReleaseRequest(.stable,draft:draft,preview:true,token:"synthetic-token")
        let body=try XCTUnwrap(JSONSerialization.jsonObject(with:try XCTUnwrap(request.httpBody)) as? [String:Any])
        XCTAssertEqual(body["ref"] as? String,"release-candidate")
        XCTAssertEqual((body["inputs"] as? [String:String])?["preview_only"],"true")
        XCTAssertEqual((body["inputs"] as? [String:String])?["prepare_public_build"],"false")
        let preparation=try ActionsUpdateCheck.publicReleaseRequest(.stable,draft:draft,preview:false,prepare:true,token:"synthetic-token")
        let prepared=try XCTUnwrap(JSONSerialization.jsonObject(with:try XCTUnwrap(preparation.httpBody)) as? [String:Any])
        XCTAssertEqual(prepared["ref"] as? String,"release-candidate")
        XCTAssertEqual((prepared["inputs"] as? [String:String])?["prepare_public_build"],"true")
        XCTAssertThrowsError(try ActionsUpdateCheck.publicReleaseRequest(.stable,draft:draft,preview:false,token:"synthetic-token"))
        XCTAssertThrowsError(try ActionsUpdateCheck.publicReleaseRequest(.stable,draft:draft,preview:true,prepare:true,token:"synthetic-token"))
        XCTAssertNil(PublicPublishingDraft(version:"00.4.23",build:"369",notes:"",updateREADME:true))
        XCTAssertNil(PublicPublishingDraft(version:"0.4.23",build:"107",notes:"",updateREADME:true))
        XCTAssertNil(PublicPublishingDraft(version:"0.4.23",build:"369",notes:"<!-- injected -->",updateREADME:true))
    }
    func testActionsChannelRequests()throws {
        let main=ActionsUpdateCheck.runsPath(channel:.main)
        let candidate=ActionsUpdateCheck.runsPath(channel:.candidate)
        XCTAssertEqual(main,"actions/runs?branch=developer&per_page=30")
        XCTAssertEqual(candidate,"actions/runs?branch=release-candidate")
        XCTAssertNotEqual(main,candidate)
        XCTAssertEqual(ActionsBuildChannel.persisted("release/public-candidate"),.candidate)
        XCTAssertEqual(ActionsBuildChannel.persisted("release-candidate"),.candidate)
    }
    func testCandidateDiscoveryFiltersAndOrdersRepositoryRuns()throws {
        func run(_ id:Int,_ number:Int,_ path:String=".github/workflows/ios.yml",_ branch:String="release-candidate",_ event:String="push",_ conclusion:String="success",_ repo:String="jxz4y/GarlicTransfer-iOS")->[String:Any] {
            ["id":id,"run_number":number,"path":path,"head_branch":branch,"event":event,"conclusion":conclusion,"head_repository":["full_name":repo],"head_sha":String(repeating:"a",count:40)]
        }
        let data=try JSONSerialization.data(withJSONObject:["workflow_runs":[
            run(448,360),run(449,361),run(451,363),run(900,900,".github/workflows/other.yml"),
            run(901,901,".github/workflows/ios.yml","main"),
            run(907,907,".github/workflows/ios.yml","release/public-candidate"),
            run(902,902,".github/workflows/ios.yml","release-candidate","workflow_dispatch"),
            run(903,903,".github/workflows/ios.yml","release-candidate","push","failure"),
            run(904,904,".github/workflows/ios.yml","release-candidate","push","success","other/repo"),
            run(905,905,".github/workflows/ios.yml","release-candidate","push","cancelled"),
            run(906,906,".github/workflows/ios.yml","release-candidate","push","")
        ]])
        XCTAssertEqual(try ActionsUpdateCheck.eligibleRunIDs(data,channel:.candidate),[451,449,448])
        let devData=try JSONSerialization.data(withJSONObject:["workflow_runs":[
            run(910,910,".github/workflows/ios.yml","developer"),
            run(911,911,".github/workflows/ios.yml","main"),
            run(915,915,".github/workflows/ios.yml","dev"),
            run(912,912,".github/workflows/other.yml","developer"),
            run(913,913,".github/workflows/ios.yml","developer","workflow_dispatch"),
            run(914,914,".github/workflows/ios.yml","developer","push","failure")
        ]])
        XCTAssertEqual(try ActionsUpdateCheck.eligibleRunIDs(devData,channel:.main),[910])
        XCTAssertTrue(ActionsUpdateCheck.runsPath(channel:.candidate).hasPrefix("actions/runs?"))
        let project=Data("MARKETING_VERSION: 0.4.23\nCURRENT_PROJECT_VERSION: 112\nGARLIC_CI_BUILD_OFFSET: 88\n".utf8)
        XCTAssertEqual(ActionsUpdateCheck.versionFromProject(project,runNumber:361)?.build,449)
    }
    func testActionsMetadata()throws {
        let version=try XCTUnwrap(ActionsUpdateCheck.versionFromProject(Data("MARKETING_VERSION: 0.4.98\nCURRENT_PROJECT_VERSION: 109\n".utf8)))
        XCTAssertEqual(version.build,109)
        let digest="sha256:"+String(repeating:"a",count:64)
        let json=try JSONSerialization.data(withJSONObject:["artifacts":[
            ["id":5,"name":"GarlicTransfer-iOS-0.4.98","size_in_bytes":1024,"expired":false,"digest":digest],
            ["id":6,"name":"GarlicTransfer-iOS-0.4.98","size_in_bytes":1024,"expired":true,"digest":digest]
        ]])
        let result=try XCTUnwrap(ActionsUpdateCheck.artifactBuild(json,version:version,run:4))
        XCTAssertEqual(result.artifactID,5)
        XCTAssertFalse(result.supportsDirectSigner)
        XCTAssertTrue(result.isActionsArtifact)
        XCTAssertTrue(result.isPrerelease)
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:version,latest:result),.devBuild)
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:AppBuildVersion(version:"0.4.97",build:108),latest:result),.outdated)
        XCTAssertEqual(result.page.path,"/jxz4y/GarlicTransfer-iOS/actions/runs/4")
        XCTAssertThrowsError(try ActionsUpdateCheck.validatedStorageURL("https://example.org/archive"))
        XCTAssertNoThrow(try ActionsUpdateCheck.validatedStorageURL("https://example.blob.core.windows.net/archive?sig=example"))
    }

    func testActionsBuildNumberAcrossMarketingVersionReset()throws {
        let previous=try XCTUnwrap(AppBuildVersion(version:"0.4.151",build:358))
        let current=try XCTUnwrap(AppBuildVersion(version:"0.4.23",build:359))
        let digest="sha256:"+String(repeating:"a",count:64)
        let json=try JSONSerialization.data(withJSONObject:["artifacts":[
            ["id":5,"name":"GarlicTransfer-iOS-0.4.23","size_in_bytes":1024,"expired":false,"digest":digest]
        ]])
        let action=try XCTUnwrap(ActionsUpdateCheck.artifactBuild(json,version:current,run:271))
        XCTAssertTrue(action.isNewer(than:previous))
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:previous,latest:action),.outdated)
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:current,latest:action),.devBuild)
        let future=try XCTUnwrap(AppBuildVersion(version:"0.4.23",build:360))
        XCTAssertFalse(action.isNewer(than:future))
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:future,latest:action),.newerUnpublished)
        let ambiguous=try XCTUnwrap(AppBuildVersion(version:"0.4.151",build:359))
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:ambiguous,latest:action),.unknown)
        var publicBuild=action
        publicBuild.isActionsArtifact=false
        XCTAssertFalse(publicBuild.isNewer(than:previous))
        XCTAssertEqual(InstalledReleaseStatus.resolve(installed:previous,latest:publicBuild),.newerUnpublished)
    }

    func testRawActionsIPASelection()throws {
        let version=try XCTUnwrap(AppBuildVersion(version:"0.4.100",build:118))
        let digest="sha256:"+String(repeating:"c",count:64)
        let data=try JSONSerialization.data(withJSONObject:["artifacts":[
            ["id":1,"name":"GarlicTransfer-iOS-0.4.100","size_in_bytes":2000,"expired":false,"digest":digest],
            ["id":2,"name":version.ipaFilename,"size_in_bytes":1900,"expired":false,"digest":digest],
            ["id":3,"name":version.ipaFilename,"size_in_bytes":1900,"expired":true,"digest":digest],
            ["id":4,"name":version.ipaFilename,"size_in_bytes":1900,"expired":false,"digest":"bad"],
            ["id":5,"name":"GarlicTransfer-iOS-0.4.99.ipa","size_in_bytes":1900,"expired":false,"digest":digest]
        ]])
        let result=try XCTUnwrap(ActionsUpdateCheck.artifactBuild(data,version:version,run:99))
        XCTAssertEqual(result.artifactID,1)
        XCTAssertEqual(result.rawIPAArtifactID,2)
        XCTAssertEqual(result.rawIPAArtifactSize,1900)
        XCTAssertEqual(result.rawIPAArtifactDigest,digest)
        XCTAssertTrue(result.hasVerifiedRawIPAArtifact)
        var incomplete=result
        incomplete.rawIPAArtifactDigest=nil
        XCTAssertFalse(incomplete.hasVerifiedRawIPAArtifact)
        incomplete=result
        incomplete.rawIPAArtifactSize=129*1024*1024
        XCTAssertFalse(incomplete.hasVerifiedRawIPAArtifact)
        XCTAssertEqual(result.digest,digest)
        XCTAssertTrue(result.supportsDirectSigner)
    }
}
