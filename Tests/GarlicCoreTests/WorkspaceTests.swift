import Foundation
import XCTest
@testable import GarlicCore

final class WorkspaceTests:XCTestCase {
    func testDetectIndependentRootsAndRejectLinks()throws {
        let fm=FileManager.default
        let root=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        defer{try? fm.removeItem(at:root)}
        for name in ["slot1","slot2"] {
            let slot=root.appendingPathComponent(name,isDirectory:true)
            let sys=slot.appendingPathComponent("sce_sys",isDirectory:true)
            try fm.createDirectory(at:sys,withIntermediateDirectories:true)
            try Data([1]).write(to:sys.appendingPathComponent("param.sfo"))
            try Data([2]).write(to:sys.appendingPathComponent("keystone"))
            try Data("{}".utf8).write(to:slot.appendingPathComponent("chives.json"))
            try Data(name.utf8).write(to:slot.appendingPathComponent("save.dat"))
        }
        XCTAssertEqual(try SaveWorkspace.roots(root).map{$0.lastPathComponent},["slot1","slot2"])
        XCTAssertThrowsError(try SaveWorkspace.archive(root))
        let archive=try SaveWorkspace.archive(root,limit:65536,single:false)
        var output:[String:Data]=[:]
        try SaveOwner.visitArchiveFiles(archive){output[$0]=$1}
        XCTAssertEqual(output["slot2/save.dat"],Data("slot2".utf8))
        try fm.createSymbolicLink(at:root.appendingPathComponent("link"),withDestinationURL:root.appendingPathComponent("slot1"))
        XCTAssertThrowsError(try SaveWorkspace.roots(root))
    }
}

extension WorkspaceTests {
    func testExportUsesCurrentEditedFiles()throws {
        let fm=FileManager.default
        let root=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        defer{try? fm.removeItem(at:root)}
        let sys=root.appendingPathComponent("sce_sys",isDirectory:true)
        try fm.createDirectory(at:sys,withIntermediateDirectories:true)
        try Data([1]).write(to:sys.appendingPathComponent("param.sfo"))
        try Data([2]).write(to:sys.appendingPathComponent("keystone"))
        try Data("{}".utf8).write(to:root.appendingPathComponent("chives.json"))
        let existing=root.appendingPathComponent("save.dat")
        let removed=root.appendingPathComponent("remove.dat")
        try Data([1]).write(to:existing)
        try Data([2]).write(to:removed)
        _=try SaveWorkspace.archive(root,limit:65536,single:false)
        try Data([3,4]).write(to:existing)
        try fm.removeItem(at:removed)
        try Data([5]).write(to:root.appendingPathComponent("new.dat"))
        var files:[String:Data]=[:]
        try SaveOwner.visitArchiveFiles(SaveWorkspace.archive(root,limit:65536,single:false)){files[$0]=$1}
        XCTAssertEqual(files["save.dat"],Data([3,4]))
        XCTAssertEqual(files["new.dat"],Data([5]))
        XCTAssertNil(files["remove.dat"])
    }
}

extension WorkspaceTests {
    func testExperimentalFolderNormalizesRootWithoutChangingArchive()throws {
        let fm=FileManager.default
        let parent=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:parent,withIntermediateDirectories:true)
        defer{try? fm.removeItem(at:parent)}
        let entries:[SaveOwner.HandoffEntry]=[
            .init(name:"outer/slot/chives.json",bytes:Data("{}".utf8)),
            .init(name:"outer/slot/sce_sys/param.sfo",bytes:Data([1])),
            .init(name:"outer/slot/sce_sys/keystone",bytes:Data([2])),
            .init(name:"outer/slot/save.dat",bytes:Data([3,4]))
        ]
        let archive=try SaveOwner.storedZIP(entries,limit:65536)
        let source=parent.appendingPathComponent("original.zip")
        try archive.write(to:source)
        let folder=parent.appendingPathComponent("Test save",isDirectory:true)
        try SaveWorkspace.extractSingleFolder(from:source,to:folder)
        XCTAssertEqual(try SaveWorkspace.roots(folder).map{$0.standardizedFileURL.path},[folder.standardizedFileURL.path])
        XCTAssertEqual(try Data(contentsOf:folder.appendingPathComponent("save.dat")),Data([3,4]))
        XCTAssertEqual(try Data(contentsOf:source),archive)
        try Data([9]).write(to:folder.appendingPathComponent("save.dat"))
        XCTAssertThrowsError(try SaveWorkspace.extractSingleFolder(from:source,to:folder))
        XCTAssertEqual(try Data(contentsOf:folder.appendingPathComponent("save.dat")),Data([9]))
        XCTAssertEqual(try Data(contentsOf:source),archive)
        let invalid=parent.appendingPathComponent("invalid.zip")
        try SaveOwner.storedZIP(entries+[.init(name:"unrelated.dat",bytes:Data([5]))],limit:65536).write(to:invalid)
        let rejected=parent.appendingPathComponent("Rejected")
        XCTAssertThrowsError(try SaveWorkspace.extractSingleFolder(from:invalid,to:rejected))
        XCTAssertFalse(fm.fileExists(atPath:rejected.path))
        XCTAssertFalse(try fm.contentsOfDirectory(atPath:parent.path).contains(where:{$0.hasPrefix("extract-")}))
    }
}

extension WorkspaceTests {
    func testSelectedExportUsesOriginalSlotNamesAndPreservesDuplicates()throws {
        let fm=FileManager.default
        let root=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        defer{try? fm.removeItem(at:root)}
        var inputs:[(id:UUID,url:URL)]=[]
        for (index,name) in ["sdimg_SAVEDATASARC0001","sdimg_SAVEDATASARC0001","sdimg_sce_sdmemory"].enumerated() {
            let id=UUID()
            let folder=root.appendingPathComponent(id.uuidString,isDirectory:true)
            let sys=folder.appendingPathComponent("sce_sys",isDirectory:true)
            try fm.createDirectory(at:sys,withIntermediateDirectories:true)
            let metadata=try JSONSerialization.data(withJSONObject:["schema_version":1,"platform":"PS5","encrypted_name":name,"original_image_size_bytes":8388608])
            try metadata.write(to:folder.appendingPathComponent("chives.json"))
            try Data([1]).write(to:sys.appendingPathComponent("param.sfo"))
            try Data([2]).write(to:sys.appendingPathComponent("keystone"))
            try Data([UInt8(index)]).write(to:folder.appendingPathComponent("save.dat"))
            inputs.append((id,folder))
        }
        let zip=root.appendingPathComponent("export.zip")
        try SaveWorkspace.archiveSelected(inputs,to:zip,limit:65536)
        var output:[String:Data]=[:]
        try SaveOwner.visitArchiveFiles(Data(contentsOf:zip)){output[$0]=$1}
        XCTAssertEqual(output["SAVEDATASARC0001/save.dat"],Data([0]))
        XCTAssertEqual(output["SAVEDATASARC0001 (2)/save.dat"],Data([1]))
        XCTAssertEqual(output["sce_sdmemory/save.dat"],Data([2]))
        XCTAssertEqual(output["sce_sdmemory/sce_sys/keystone"],Data([2]))
        XCTAssertEqual(output.count,12)
        XCTAssertFalse(output.keys.contains{key in inputs.contains{key.contains($0.id.uuidString)}})
        let extracted=root.appendingPathComponent("reimport",isDirectory:true)
        try fm.createDirectory(at:extracted,withIntermediateDirectories:true)
        try SaveOwner.extractArchive(at:zip,to:extracted)
        XCTAssertEqual(try SaveWorkspace.roots(extracted).count,3)
    }
}
