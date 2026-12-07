import Darwin
import Foundation

/// Atomically writes UTF-8 data to a brand-new local file with private permissions (0600).
/// Refuses to overwrite any existing file, symlink, or directory.
public enum AtomicFileWriter {
    public static func ensureDestinationAvailable(at url: URL) throws {
        let path = url.path
        var st = stat()
        if lstat(path, &st) == 0 {
            throw ExporterError.destinationExists(path: path)
        }
    }

    public static func writeNewPrivateFile(data: Data, to url: URL) throws {
        try ensureDestinationAvailable(at: url)

        let parent = url.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: parent.path) {
            do {
                try fm.createDirectory(
                    at: parent,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
            } catch {
                throw ExporterError.fileWriteFailed(detail: "cannot_create_parent_directory")
            }
        }

        let tmpURL = parent.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        if fd < 0 {
            throw ExporterError.fileWriteFailed(detail: "cannot_create_temp_file_errno_\(errno)")
        }

        var closed = false
        defer {
            if !closed {
                _ = close(fd)
            }
            _ = unlink(tmpURL.path)
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let basePtr = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let remaining = rawBuffer.count - totalWritten
                let written = Darwin.write(fd, basePtr.advanced(by: totalWritten), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ExporterError.fileWriteFailed(detail: "write_failed_errno_\(errno)")
                }
                totalWritten += written
            }
        }

        if fchmod(fd, mode_t(0o600)) != 0 {
            throw ExporterError.fileWriteFailed(detail: "fchmod_failed_errno_\(errno)")
        }
        if fsync(fd) != 0 {
            throw ExporterError.fileWriteFailed(detail: "fsync_failed_errno_\(errno)")
        }
        if close(fd) != 0 {
            closed = true
            throw ExporterError.fileWriteFailed(detail: "close_failed_errno_\(errno)")
        }
        closed = true

        // `link` atomically binds the new directory entry and fails with EEXIST
        // if another file appeared at `url.path`, preventing any silent overwrite.
        if link(tmpURL.path, url.path) != 0 {
            if errno == EEXIST {
                throw ExporterError.destinationExists(path: url.path)
            }
            throw ExporterError.fileWriteFailed(detail: "link_failed_errno_\(errno)")
        }
    }
}
