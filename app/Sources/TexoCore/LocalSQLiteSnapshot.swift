import Darwin
import Foundation
import SQLite3

/// Read-only snapshots for offline diagnostics. These never connect to session hosts.
public enum CoreStateSnapshot {
    public static func objects(root: String) -> [[String:Any]]? {
        let legacy=URL(fileURLWithPath:root).appendingPathComponent("state.json")
        let database=SQLiteCollections.databaseURL(for:legacy)
        if !FileManager.default.fileExists(atPath:database.path) {
            guard !FileManager.default.fileExists(atPath:database.appendingPathExtension("migrated").path),
                  let bytes=try? Data(contentsOf:legacy),
                  let object=try? SQLiteCollections.object(bytes) else {return nil}
            return object["sessions"] as? [[String:Any]]
        }
        guard let db = try? ReadOnlySQLite.open(database, busyTimeout: 10_000) else { return nil }
        defer { sqlite3_close_v2(db) }
        guard sqlite3_exec(db,"BEGIN",nil,nil,nil)==SQLITE_OK else {return nil}
        defer {sqlite3_exec(db,"ROLLBACK",nil,nil,nil)}
        var version:OpaquePointer?
        guard sqlite3_prepare_v2(db,"PRAGMA user_version",-1,&version,nil)==SQLITE_OK,let version else {return nil}
        let supported=sqlite3_step(version)==SQLITE_ROW && sqlite3_column_int64(version,0)==1
        sqlite3_finalize(version)
        guard supported else {return nil}
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(db,"SELECT body FROM records WHERE collection='sessions' ORDER BY position,key",-1,&statement,nil)==SQLITE_OK,let statement else {return nil}
        defer {sqlite3_finalize(statement)}
        var records:[[String:Any]]=[]
        while true {
            let result=sqlite3_step(statement)
            if result==SQLITE_DONE {return records}
            guard result==SQLITE_ROW,let pointer=sqlite3_column_blob(statement,0) else {return nil}
            let bytes=Data(bytes:pointer,count:Int(sqlite3_column_bytes(statement,0)))
            guard let raw=try? JSONSerialization.jsonObject(with:bytes,options:.fragmentsAllowed) else {return nil}
            if let object=raw as? [String:Any] {records.append(object)}
        }
    }
}

/// SQLite backup includes committed WAL pages without changing the source store.
public enum LocalSQLiteSnapshot {
    public static func copy(from source:URL,to destination:URL) throws {
        try FileManager.default.createDirectory(at:destination.deletingLastPathComponent(),withIntermediateDirectories:true)
        let fd=Darwin.open(destination.path,O_WRONLY|O_CREAT|O_EXCL,0o600)
        guard fd>=0 else {throw SQLiteCollections.Failure(message:"无法创建独立数据库快照")}
        Darwin.close(fd)
        var complete=false
        defer {if !complete {try? FileManager.default.removeItem(at:destination)}}
        var writer:OpaquePointer?
        defer {if let writer {sqlite3_close_v2(writer)}}
        guard let reader = try? ReadOnlySQLite.open(source, busyTimeout: 10_000),
              sqlite3_open_v2(destination.path,&writer,SQLITE_OPEN_READWRITE|SQLITE_OPEN_FULLMUTEX,nil)==SQLITE_OK,
              let writer else {throw SQLiteCollections.Failure(message:"无法打开独立数据库快照")}
        defer {sqlite3_close_v2(reader)}
        sqlite3_busy_timeout(writer,10_000)
        guard let backup=sqlite3_backup_init(writer,"main",reader,"main") else {throw SQLiteCollections.Failure(message:"无法开始数据库快照")}
        let deadline=Date().addingTimeInterval(10)
        var result=sqlite3_backup_step(backup,-1)
        while (result==SQLITE_BUSY || result==SQLITE_LOCKED),Date()<deadline {
            Thread.sleep(forTimeInterval:0.02);result=sqlite3_backup_step(backup,-1)
        }
        let finished=sqlite3_backup_finish(backup)
        guard result==SQLITE_DONE,finished==SQLITE_OK else {throw SQLiteCollections.Failure(message:"无法完成数据库快照")}
        // A detached snapshot must be readable without source WAL/SHM files.
        // backup copies the source header, including its WAL journal mode.
        guard sqlite3_exec(writer,"PRAGMA journal_mode=DELETE",nil,nil,nil)==SQLITE_OK else {throw SQLiteCollections.Failure(message:"无法封存独立数据库快照")}
        complete=true
    }
}
