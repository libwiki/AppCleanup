import CryptoKit
import Darwin
import Foundation

struct DirectoryFingerprint: Codable, Equatable, Sendable {
    let digest: String
    let entries: Int
}

struct DirectoryReview: Codable, Sendable {
    let fingerprint: DirectoryFingerprint?
    let issue: String?
    var removalIssue: RemovalIssue? = nil

    static func capture(path: String, identity: Identity, cancelled: () -> Bool = { false }) -> DirectoryReview {
        do {
            return DirectoryReview(fingerprint: try fingerprintDirectory(path, identity: identity, cancelled: cancelled), issue: nil)
        } catch {
            return DirectoryReview(fingerprint: nil, issue: error.localizedDescription, removalIssue: RemovalIssue.from(error))
        }
    }

    static func verify(_ preview: DirectoryReview?, path: String, identity: Identity) throws -> DirectoryFingerprint {
        guard let expected = preview?.fingerprint else {
            if let issue = preview?.removalIssue { throw issue }
            throw CleanupError(preview?.issue ?? "整目录缺少有效预览，请重新预览")
        }
        let current = try fingerprintDirectory(path, identity: identity, cancelled: { false })
        guard current == expected else { throw CleanupError("目录内容已变化，已跳过，请重新预览") }
        return current
    }
}

private struct DirectoryEntry: Equatable {
    let device: Int32
    let inode: UInt64
    let mode: UInt16
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int

    init(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if let issue = RemovalIssue.from(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)) { throw issue }
            throw CleanupError("目录中的文件已变化或无法读取，请重新预览")
        }
        device = info.st_dev
        inode = info.st_ino
        mode = info.st_mode
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }

    var isDirectory: Bool { mode & UInt16(S_IFMT) == UInt16(S_IFDIR) }
}

private func fingerprintDirectory(_ root: String, identity: Identity, cancelled: () -> Bool) throws -> DirectoryFingerprint {
    guard identity.isDirectory, Identity.read(root) == identity, canonicalLocation(root),
          let mounts = mountPoints(), !intersectsMount(root, mounts: mounts) else {
        throw CleanupError("目录身份或挂载状态无法核实，请重新预览")
    }

    var digest = SHA256()
    var count = 0
    let changed = CleanupError("目录内容在检查时发生变化，请重新预览")

    func append<T: FixedWidthInteger>(_ value: T) {
        var bytes = value.littleEndian
        withUnsafeBytes(of: &bytes) { digest.update(bufferPointer: $0) }
    }

    func walk(_ directory: String, relative: String, expected: DirectoryEntry) throws {
        if cancelled() { throw CancellationError() }
        guard canonicalLocation(directory), try DirectoryEntry(directory) == expected else { throw changed }
        let contents: [String]
        do {
            contents = try files.contentsOfDirectory(atPath: directory).sorted()
        } catch {
            if let issue = RemovalIssue.from(error) { throw issue }
            throw CleanupError("无法读取目录内容，请在访达核对后重新预览")
        }
        for name in contents {
            if cancelled() { throw CancellationError() }
            let path = directory + "/" + name
            let child = relative.isEmpty ? name : relative + "/" + name
            let entry = try DirectoryEntry(path)
            guard entry.device == identity.device else { throw CleanupError("目录跨越挂载点，请重新预览") }
            append(UInt64(child.utf8.count))
            digest.update(data: Data(child.utf8))
            append(entry.device)
            append(entry.inode)
            append(entry.mode)
            append(entry.size)
            append(Int64(entry.modifiedSeconds))
            append(Int64(entry.modifiedNanos))
            append(Int64(entry.changedSeconds))
            append(Int64(entry.changedNanos))
            count += 1
            if entry.isDirectory { try walk(path, relative: child, expected: entry) }
        }
        guard try DirectoryEntry(directory) == expected else { throw changed }
    }

    let rootEntry = try DirectoryEntry(root)
    try walk(root, relative: "", expected: rootEntry)
    guard Identity.read(root) == identity else { throw changed }
    // Exclude the root metadata from the digest because moving it to Trash changes its ctime.
    let checksum = digest.finalize().map { String(format: "%02x", $0) }.joined()
    return DirectoryFingerprint(digest: checksum, entries: count)
}
