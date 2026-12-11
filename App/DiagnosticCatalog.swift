import Foundation

/// The catalog is bundled with the app and also read by the support bot.
/// Classification is conservative: no generic "failed" or timeout guessing.
enum DiagnosticCatalog {
    struct Entry:Decodable {
        let code:String
        let severity:String
        let match:[String]
    }
    private struct Catalog:Decodable {
        let schema:Int
        let entries:[Entry]
    }
    private static let entries:[Entry] = {
        guard let url=Bundle.main.url(forResource:"DiagnosticCatalog",withExtension:"json"),
              let data=try? Data(contentsOf:url),
              let catalog=try? JSONDecoder().decode(Catalog.self,from:data),
              catalog.schema==1 else{return []}
        return catalog.entries
    }()
    static func prefix(for message:String)->String {
        guard let entry=entries.first(where:{entry in
            entry.match.contains(where:{message.range(of:$0,options:.caseInsensitive) != nil})
        }) else{return ""}
        return "[\(entry.severity)] [\(entry.code)] "
    }
}
