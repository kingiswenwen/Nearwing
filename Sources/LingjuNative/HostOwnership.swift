import Darwin
import Foundation

/// One opt-in host per local application data directory. Advisory lock only:
/// normal settings edits and regular viewers remain available. No lock file,
/// daemon, PID lookup, or external registry. The descriptor cannot be inherited.
final class HostOwnership {
    private let descriptor: Int32
    private let path: String

    init(_ store: SettingsStore, createIfMissing: Bool = false) throws {
        let folder = store.file.deletingLastPathComponent().path
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var handle = Darwin.open(folder, flags)
        // A first direct connection can legitimately precede the very
        // first settings save. Create only the private directory for flock.
        if handle < 0, errno == ENOENT, createIfMissing,
            Darwin.mkdir(folder, 0o700) == 0 || errno == EEXIST {
            handle = Darwin.open(folder, flags)
        }
        guard handle >= 0 else { throw SettingsIssue.changedOnDisk }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            _ = Darwin.close(handle)
            if failure == EWOULDBLOCK || failure == EAGAIN { throw HostIssue.anotherHost }
            throw SettingsIssue.changedOnDisk
        }
        path = folder
        descriptor = handle
        guard isCurrent else { throw SettingsIssue.changedOnDisk }
    }

    var isCurrent: Bool {
        var opened = stat()
        var named = stat()
        return fstat(descriptor, &opened) == 0 && lstat(path, &named) == 0 && opened.st_dev == named.st_dev
            && opened.st_ino == named.st_ino && opened.st_nlink > 0
    }

    deinit { _ = Darwin.close(descriptor) }
}
