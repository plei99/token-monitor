import Foundation
import SQLite3

/// Keep the same single-writer contract as the v0.114.0 desktop and agent.
/// The connection must survive until the daemon stops, including between scans.
final class CollectorLease {
    private let db: OpaquePointer

    init?(directory: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        // Foundation retains the /var alias. SQLite checks every path component
        // with NOFOLLOW, so canonicalize the existing directory, not the file.
        guard let resolved = realpath(directory.path, nil) else { return nil }
        defer { free(resolved) }
        let path = String(cString: resolved) + "/collector-lock.sqlite"
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        guard sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        // Pre-lock releases used an unmarked PID file. Marked PID files may
        // be stale after a crash; ownership is decided by SQLite in that case.
        if let raw = try? String(contentsOf: directory.appendingPathComponent("agent.pid"), encoding: .utf8),
           let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           pid > 0, pid != getpid(), kill(pid, 0) == 0 || errno == EPERM {
            sqlite3_close(handle)
            return nil
        }
        db = handle
    }

    deinit { sqlite3_close(db) }
}
