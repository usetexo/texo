import Darwin
import Foundation

/// Cache reads never create files, follow symlinks, download or migrate data.
/// Check the allocation budget before reading and reject a changing file.
public enum LocalHistoryFile {
    public enum Failure: Error { case tooLarge, unavailable, changed }
    public static func byteCount(_ url: URL, limit: Int) throws -> Int? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        defer { close(fd) }
        var value=stat()
        guard fstat(fd,&value)==0,value.st_mode & S_IFMT == S_IFREG,value.st_size>=0 else {throw Failure.unavailable}
        guard value.st_size<=limit else {throw Failure.tooLarge}
        return Int(value.st_size)
    }
    public static func read(_ url: URL, limit: Int) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size >= 0 else { throw Failure.unavailable }
        guard before.st_size <= limit else { throw Failure.tooLarge }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: min(65536, max(1, limit)))
        while true {
            let n = Darwin.read(fd, &buffer, min(buffer.count, limit - bytes.count + 1))
            if n < 0 { throw Failure.unavailable }
            if n == 0 { break }
            guard n <= limit - bytes.count else { throw Failure.tooLarge }
            bytes.append(contentsOf: buffer.prefix(n))
        }
        var after = stat()
        guard fstat(fd, &after) == 0, before.st_ino == after.st_ino, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              bytes.count == before.st_size else { throw Failure.changed }
        return bytes
    }
}
