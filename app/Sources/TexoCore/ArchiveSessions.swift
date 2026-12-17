import Foundation
import SQLite3

/// Read the broker's archive flags before the first account sync. No titles or transcript
/// contents are copied; the broker remains the authority for the archive records.
public enum ArchiveSessions {
    public static func ids(root: String = Paths.root()) -> Set<String> {
        struct Record: Decodable { var id: String; var archived: Bool? }
        struct State: Decodable { var sessions: [Record] }
        let legacy = URL(fileURLWithPath:root).appendingPathComponent("state.json")
        let database = SQLiteCollections.databaseURL(for:legacy)
        if FileManager.default.fileExists(atPath:database.path) {
            // Never consult the frozen JSON after migration, including on errors.
            guard let db = try? ReadOnlySQLite.open(database, busyTimeout: 10_000) else { return [] }
            defer { sqlite3_close_v2(db) }
            var statement:OpaquePointer?
            guard sqlite3_prepare_v2(db,"SELECT body FROM records WHERE collection='sessions'",-1,&statement,nil)==SQLITE_OK,let statement else {return []}
            defer {sqlite3_finalize(statement)}
            var ids=Set<String>()
            while true {
                let result=sqlite3_step(statement)
                if result==SQLITE_DONE {return ids}
                guard result==SQLITE_ROW else {return []}
                if let pointer=sqlite3_column_blob(statement,0) {
                    let data=Data(bytes:pointer,count:Int(sqlite3_column_bytes(statement,0)))
                    if let record=try? JSONDecoder().decode(Record.self,from:data),record.archived==true {ids.insert(record.id)}
                }
            }
        }
        guard !FileManager.default.fileExists(atPath:database.appendingPathExtension("migrated").path),
              let data = try? Data(contentsOf:legacy),
              let state = try? JSONDecoder().decode(State.self, from:data) else {return []}
        return Set(state.sessions.filter {$0.archived==true}.map(\.id))
    }
}
