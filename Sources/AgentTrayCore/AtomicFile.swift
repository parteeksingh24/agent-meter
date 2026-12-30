import Darwin
import Foundation

/// Replaces a file atomically via a `0600` temporary sibling inside a `0700` directory
enum AtomicFile {
    static func write(_ data: Data, to url: URL, prefix: String, enforceDirectoryPermissions: Bool = false) throws {
        let folder = url.deletingLastPathComponent()
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if enforceDirectoryPermissions {
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
        let temporary = folder.appendingPathComponent(".\(prefix)-\(UUID().uuidString).json")
        guard files.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            unlink(temporary.path)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
