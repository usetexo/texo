import Foundation
import SQLite3
import Darwin

/// Storage only. Record encoding, account ownership and encryption stay in the models.
/// Connections are scoped to an operation; no writer can continue into an unlinked DB.
final class SQLiteCollections: @unchecked Sendable {
    struct Row { var key: String; var body: Data; var position: Int64 }
    struct Failure: LocalizedError { let message: String; var errorDescription: String? { message } }
    let url: URL
    private let kind: String
    private let lock = NSRecursiveLock()
    private var active: OpaquePointer?
    nonisolated(unsafe) private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    static func object(_ data:Data) throws -> [String:Any] {
        guard let object=try JSONSerialization.jsonObject(with:data) as? [String:Any] else {throw Failure(message:"本地数据库记录格式无效")}
        return object
    }
    static func databaseURL(for legacy: URL) -> URL { legacy.deletingPathExtension().appendingPathExtension("sqlite3") }

    private var marker:URL {url.appendingPathExtension("migrated")}
    init(url: URL, kind: String) throws {
        self.url=url;self.kind=kind
        if FileManager.default.fileExists(atPath:marker.path),!FileManager.default.fileExists(atPath:url.path) {throw Failure(message:"迁移后的数据库缺失，不能恢复过期 JSON")}

        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        let fd=url.withUnsafeFileSystemRepresentation { path in path.map {Darwin.open($0,O_WRONLY|O_CREAT|O_EXCL,0o600)} ?? -1 }
        if fd>=0 {Darwin.close(fd)} else if errno != EEXIST {throw Failure(message:"无法创建本地数据库")}
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
        try connection { db in
            try execute("PRAGMA journal_mode=WAL", db:db)
            try execute("PRAGMA synchronous=FULL", db:db)
            try execute("BEGIN IMMEDIATE", db:db)
            do {
                try execute("CREATE TABLE IF NOT EXISTS metadata(key TEXT PRIMARY KEY,value BLOB NOT NULL) WITHOUT ROWID", db:db)
                try execute("CREATE TABLE IF NOT EXISTS records(collection TEXT NOT NULL,key TEXT NOT NULL,body BLOB NOT NULL,position INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(collection,key)) WITHOUT ROWID", db:db)
                if FileManager.default.fileExists(atPath:marker.path),try metadata("imported")==nil {throw Failure(message:"迁移后的数据库缺少检查点")}
                if let saved=try metadata("kind") {guard saved==Data(kind.utf8) else {throw Failure(message:"本地数据库类型不匹配")}}
                else {try setMetadata("kind",Data(kind.utf8));try execute("PRAGMA user_version=1", db:db)}
                try execute("COMMIT", db:db)
            } catch {try? execute("ROLLBACK", db:db);throw error}
        }
    }
    private func connection<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock();defer {lock.unlock()}
        if let active {return try body(active)}
        var db:OpaquePointer?
        let result=sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READWRITE|SQLITE_OPEN_FULLMUTEX,nil)
        guard result==SQLITE_OK,let db else {if let db {sqlite3_close_v2(db)};throw Failure(message:"无法打开本地数据库，已保留原数据")}
        active=db;defer {active=nil;sqlite3_close_v2(db)}
        sqlite3_busy_timeout(db,10_000)
        var version:OpaquePointer?
        guard sqlite3_prepare_v2(db,"PRAGMA user_version",-1,&version,nil)==SQLITE_OK,let version else {throw failure(db)}
        let step=sqlite3_step(version)
        let schema=step==SQLITE_ROW ? sqlite3_column_int64(version,0) : -1
        sqlite3_finalize(version)
        guard schema>=0 && schema<=1 else {throw Failure(message:"本地数据库版本不兼容或已损坏，已保留原数据")}
        if FileManager.default.fileExists(atPath:marker.path),schema != 1 {throw Failure(message:"迁移后的数据库为空或已损坏")}
        try execute("PRAGMA synchronous=FULL",db:db)
        return try body(db)
    }
    private func failure(_ db:OpaquePointer)->Failure {Failure(message:"本地数据库操作失败："+String(cString:sqlite3_errmsg(db)))}
    private enum Value {case text(String),blob(Data),number(Int64)}
    private func statement(_ sql:String,_ values:[Value],_ db:OpaquePointer) throws -> OpaquePointer {
        var pointer:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&pointer,nil)==SQLITE_OK,let pointer else {throw failure(db)}
        do {
            for (offset,value) in values.enumerated() {
                let index=Int32(offset+1);let result:Int32
                switch value {
                case .text(let text): result=text.withCString {sqlite3_bind_text(pointer,index,$0,Int32(text.utf8.count),Self.transient)}
                case .blob(let data):
                    result=data.isEmpty ? sqlite3_bind_zeroblob(pointer,index,0) : data.withUnsafeBytes {sqlite3_bind_blob(pointer,index,$0.baseAddress,Int32($0.count),Self.transient)}
                case .number(let number):result=sqlite3_bind_int64(pointer,index,number)
                }
                guard result==SQLITE_OK else {throw failure(db)}
            }
            return pointer
        } catch {sqlite3_finalize(pointer);throw error}
    }
    private func execute(_ sql:String,_ values:[Value]=[],db:OpaquePointer) throws {
        let statement=try statement(sql,values,db);defer {sqlite3_finalize(statement)}
        var result=sqlite3_step(statement)
        while result==SQLITE_ROW {result=sqlite3_step(statement)}
        guard result==SQLITE_DONE else {throw failure(db)}
    }
    private func data(_ statement:OpaquePointer,_ column:Int32)->Data {
        let count=Int(sqlite3_column_bytes(statement,column))
        guard count>0,let pointer=sqlite3_column_blob(statement,column) else {return Data()}
        return Data(bytes:pointer,count:count)
    }
    func metadata(_ key:String) throws -> Data? {try connection {db in
        let statement=try statement("SELECT value FROM metadata WHERE key=?1",[.text(key)],db);defer {sqlite3_finalize(statement)}
        let result=sqlite3_step(statement)
        if result==SQLITE_DONE {return nil};guard result==SQLITE_ROW else {throw failure(db)}
        return data(statement,0)
    }}
    func setMetadata(_ key:String,_ value:Data) throws {try connection {db in
        try execute("INSERT INTO metadata VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value WHERE value!=excluded.value",[.text(key),.blob(value)],db:db)
    }}
    func rows(_ collection:String) throws -> [Row] {try connection {db in
        let statement=try statement("SELECT key,body,position FROM records WHERE collection=?1 ORDER BY position,key",[.text(collection)],db);defer {sqlite3_finalize(statement)}
        var result:[Row]=[]
        while true {
            let next=sqlite3_step(statement)
            if next==SQLITE_DONE {return result};guard next==SQLITE_ROW else {throw failure(db)}
            result.append(Row(key:String(decoding:data(statement,0),as:UTF8.self),body:data(statement,1),position:sqlite3_column_int64(statement,2)))
        }
    }}
    func put(_ collection:String,_ key:String,_ body:Data,position:Int64=0) throws {try connection {db in
        try execute("INSERT INTO records VALUES (?1,?2,?3,?4) ON CONFLICT(collection,key) DO UPDATE SET body=excluded.body,position=excluded.position WHERE body!=excluded.body OR position!=excluded.position",[.text(collection),.text(key),.blob(body),.number(position)],db:db)
    }}
    func remove(_ collection:String,_ key:String) throws {try connection {db in
        try execute("DELETE FROM records WHERE collection=?1 AND key=?2",[.text(collection),.text(key)],db:db)
    }}
    func transaction<T>(_ body:() throws ->T) throws ->T {try connection {db in
        try execute("BEGIN IMMEDIATE",db:db)
        do {
            let result=try body();try execute("COMMIT",db:db)
            if try metadata("imported") != nil,!FileManager.default.fileExists(atPath:marker.path) {
                guard FileManager.default.createFile(atPath:marker.path,contents:Data("SQLite is authoritative; legacy JSON is a frozen backup.\n".utf8),attributes:[.posixPermissions:0o600]) else {throw Failure(message:"无法记录数据库迁移检查点")}
                let handle=try FileHandle(forWritingTo:marker);try handle.synchronize();try handle.close()
                let directory=Darwin.open(url.deletingLastPathComponent().path,O_RDONLY);if directory>=0 {defer {Darwin.close(directory)};guard Darwin.fsync(directory)==0 else {throw Failure(message:"无法同步迁移检查点")}}
            }
            return result
        }
        catch {try? execute("ROLLBACK",db:db);throw error}
    }}
}
