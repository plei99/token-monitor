import Darwin
import Foundation

/// The caller verifies this account and organization against Claude auth status.
/// Never create a new anonymous identity from text that happens to lack an email.
func claudeCLIUsage(accountKey: String) -> [String: Any]? {
    guard let cli = ClaudeUsageProbe.executable else { return nil }
    return ClaudeUsageProbe.read(executable: cli, accountKey: accountKey)
}

enum ClaudeUsageProbe {
    typealias Row = [String: Any]

    private struct BinaryKey: Hashable {
        let path: String
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int

        static func read(_ path: String) -> BinaryKey? {
            var st = stat()
            guard stat(path, &st) == 0 else { return nil }
            return BinaryKey(
                path: path,
                dev: st.st_dev,
                ino: st.st_ino,
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec
            )
        }
    }

    private static let versionCacheLock = NSLock()
    private static var supportsPrintCache = [BinaryKey: Bool]()

    static var executable: URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [home.appendingPathComponent(".local/bin/claude"),
                          URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
                          URL(fileURLWithPath: "/usr/local/bin/claude")]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static let restricted = ["--setting-sources", "user",
        "--settings", #"{"disableAllHooks":true,"disableDeepLinkRegistration":"disable"}"#, "--strict-mcp-config"]

    static func authStatus() -> Row? {
        guard let binary = executable?.resolvingSymlinksInPath().path,
              let text = run(binary, restricted + ["auth", "status", "--json"], 5) else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Row
    }

    static func read(executable: URL, accountKey: String, timeout: TimeInterval = 30) -> Row? {
        guard accountKey.range(of: #"^sha256:[a-f0-9]{64}$"#, options: .regularExpression) != nil else { return nil }
        // Pinning the resolved binary keeps an automatic upgrade from switching
        // versions between the compatibility check and the local slash command.
        let binary = executable.resolvingSymlinksInPath().path
        let flags = ["--allowed-tools", ""] + restricted
        guard cachedSupportsPrint(binary: binary, flags: flags, timeout: min(5, timeout)),
              let text = run(binary, flags + ["--tools", "", "--no-session-persistence", "-p", "--", "/usage"], timeout)
        else { return nil }
        return parse(text, accountKey: accountKey)
    }

    private static func cachedSupportsPrint(binary: String, flags: [String], timeout: TimeInterval) -> Bool {
        let key = BinaryKey.read(binary)
        if let key {
            versionCacheLock.lock()
            let cached = supportsPrintCache[key]
            versionCacheLock.unlock()
            if let cached { return cached }
        }
        guard let version = run(binary, flags + ["--version"], timeout) else { return false }
        let supported = supportsPrint(version)
        if let key {
            versionCacheLock.lock()
            if supportsPrintCache.count >= 16 { supportsPrintCache.removeAll() }
            supportsPrintCache[key] = supported
            versionCacheLock.unlock()
        }
        return supported
    }

    static func supportsPrint(_ version: String) -> Bool {
        let value = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let fields = capture(#"^(\d+)\.(\d+)\.(\d+)(?: \(Claude Code\))?$"#, value),
              let major = Int(fields[0]), let minor = Int(fields[1]), let patch = Int(fields[2])
        else { return false }
        return (major, minor, patch) >= (2, 1, 178)
    }

    private static func capture(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { i in
            Range(match.range(at: i), in: text).map { String(text[$0]) } ?? ""
        }
    }

    // Printed quota can use local time alone or month/day and a local clock.
    // A late December response may already refer to a January reset.
    private static func resetDate(_ text: String, now: Date, zone: TimeZone) -> Date? {
        let pattern = #"\bresets?:?\s*(?:([a-z]{3,4})\s*(\d{1,2}),?\s*(?:at\s*)?)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)\b"#
        var parts = DateComponents(hour: 0, minute: 0, second: 0)
        let calendarFields: [String]
        if let m = capture(pattern, text) {
            guard let h = Int(m[2]), (1...12).contains(h) else { return nil }
            let minute = Int(m[3]) ?? 0
            guard minute < 60 else { return nil }
            parts.hour = h % 12 + (m[4] == "pm" ? 12 : 0)
            parts.minute = minute
            calendarFields = m[0].isEmpty ? [] : Array(m.prefix(2))
        } else if let day = capture(#"\bresets?:?\s*([a-z]{3,4})\s*(\d{1,2})\s*(?:\([^)]*\))?\s*$"#, text) {
            calendarFields = day
        } else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        if !calendarFields.isEmpty {
            let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
            guard let month = months.firstIndex(of: calendarFields[0] == "sept" ? "sep" : calendarFields[0]),
                  let day = Int(calendarFields[1]), (1...31).contains(day) else { return nil }
            parts.month = month + 1
            parts.day = day
        }
        guard let date = cal.nextDate(after: now, matching: parts, matchingPolicy: .strict),
              date.timeIntervalSince(now) <= 8 * 86400 else { return nil }
        return date
    }

    static func parse(_ output: String, accountKey: String, now: Date = Date(), zone: TimeZone = .current) -> Row? {
        let ansi = #"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\))"#
        let clean = output.replacingOccurrences(of: ansi, with: "", options: .regularExpression).lowercased()
        var sections = [String: String]()
        var current: String?
        for rawLine in clean.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("current session") {
                current = "session"
            } else if line.hasPrefix("current week") {
                let all = #"^current week(?:\s*\(all models\))?(?:$|\s*[:\d])"#
                current = line.range(of: all, options: .regularExpression) == nil ? nil : "weekly"
            } else if line.hasPrefix("extra usage") || line.hasPrefix("current ") {
                current = nil
            }
            if let current, (sections[current]?.utf8.count ?? 0) < 1024 {
                sections[current, default: ""].append(" " + line)
            }
        }
        var windows = [Row]()
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for (kind, duration) in [("session", 300), ("weekly", 10080)] {
            let ratio = #"(?<![\d.\-])(\d{1,3}(?:\.\d+)?)\s*%\s*(used|spent|consumed|left|remaining|available)\b"#
            guard let section = sections[kind], let m = capture(ratio, section),
                  let value = Double(m[0]), (0...100).contains(value) else { continue }
            let used = ["used", "spent", "consumed"].contains(m[1]) ? value : 100 - value
            var w: Row = ["kind": kind, "windowMinutes": duration, "usedPercent": used,
                          "remainingPercent": 100 - used, "showMeter": true]
            if let reset = resetDate(section, now: now, zone: zone) { w["resetsAt"] = stamp.string(from: reset) }
            windows.append(w)
        }
        guard !windows.isEmpty else { return nil }
        return ["provider": "claude", "accountKey": accountKey, "source": "cli", "status": "ok",
                "updatedAt": stamp.string(from: now), "windows": windows]
    }

    // An isolated noninteractive process, with no project settings, shell,
    // inherited credentials, terminal or fallback that could accept workspace trust.
    private static func run(_ binary: String, _ arguments: [String], _ timeout: TimeInterval) -> String? {
        let fm = FileManager.default
        var pattern = fm.temporaryDirectory.appendingPathComponent("kelvin-claude.XXXXXX").path.utf8CString
        guard pattern.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!) != nil }) else { return nil }
        let cwd = pattern.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        defer { rmdir(cwd) }
        let directory = open(cwd, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else { return nil }
        var actions: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attr) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attr) }
        let pipe = Pipe()
        let input = pipe.fileHandleForReading.fileDescriptor
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addfchdir_np(&actions, directory) == 0,
              posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attr, 0) == 0, fcntl(input, F_SETFL, O_NONBLOCK) == 0 else { return nil }

        var env = ["USER=" + NSUserName(), "LOGNAME=" + NSUserName(), "TMPDIR=" + NSTemporaryDirectory(),
                   "HOME=" + fm.homeDirectoryForCurrentUser.path, "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                   "CLAUDE_CODE_SKIP_PROMPT_HISTORY=1", "DISABLE_AUTOUPDATER=1",
                   "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1", "NO_COLOR=1"]
        if let root = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], root.hasPrefix("/") {
            env.append("CLAUDE_CONFIG_DIR=" + root)
        }
        let argv = ([binary] + arguments).map { strdup($0) } + [nil]
        let envp = env.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil) else { return nil }
        var pid: pid_t = 0
        guard posix_spawn(&pid, binary, &actions, &attr, argv, envp) == 0 else { return nil }
        pipe.fileHandleForWriting.closeFile()
        defer { pipe.fileHandleForReading.closeFile() }
        var status: Int32 = 0
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            let count = Darwin.read(input, &buffer, buffer.count)
            if count > 0 {
                if result.count + count > 65536 { break }
                result.append(buffer, count: count)
            } else if count == 0 {
                let ended = waitpid(pid, &status, WNOHANG)
                if ended == pid { return status == 0 ? String(data: result, encoding: .utf8) : nil }
                if ended < 0 && errno != EINTR { return nil }
                usleep(20_000)
            } else if errno == EAGAIN {
                var pollfd = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
                _ = poll(&pollfd, 1, 100)
            } else if errno != EINTR { break }
        }
        kill(-pid, SIGKILL)
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        return nil
    }
}
