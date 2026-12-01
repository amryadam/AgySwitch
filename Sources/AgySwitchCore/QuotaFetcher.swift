import Foundation

public struct QuotaBucket: Equatable, Codable, Sendable {
    public let id: String
    public let name: String
    public let window: String
    public let remainingFraction: Double
    public let resetTime: Double?

    public init(id: String, name: String, window: String, remainingFraction: Double, resetTime: Double?) {
        self.id = id
        self.name = name
        self.window = window
        self.remainingFraction = remainingFraction
        self.resetTime = resetTime
    }

    public func effectiveRemainingPercent(at now: Double) -> Int {
        if let resetTime, resetTime <= now {
            return 100
        }
        return Int(floor(max(0, min(1, remainingFraction)) * 100))
    }

    public func remainingResetSeconds(at now: Double) -> Double? {
        guard let resetTime, resetTime > now else { return nil }
        return resetTime - now
    }
}

public struct QuotaGroup: Equatable, Codable, Sendable {
    public let name: String
    public let buckets: [QuotaBucket]

    public init(name: String, buckets: [QuotaBucket]) {
        self.name = name
        self.buckets = buckets
    }

    public var shortName: String {
        let lower = name.lowercased()
        if lower.contains("gemini") { return "Gemini" }
        if lower.contains("claude") || lower.contains("gpt") { return "Claude/GPT" }
        return name
    }

    public var fiveHourBucket: QuotaBucket? {
        buckets.first { $0.window == "5h" || $0.id.hasSuffix("-5h") }
    }

    public var weeklyBucket: QuotaBucket? {
        buckets.first { $0.window == "weekly" || $0.id.hasSuffix("-weekly") }
    }
}

public struct AccountQuota: Equatable, Codable, Sendable {
    public let groups: [QuotaGroup]
    public let fetchedAt: Double

    public init(groups: [QuotaGroup], fetchedAt: Double) {
        self.groups = groups
        self.fetchedAt = fetchedAt
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoStandard: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    public static func parse(jsonData: Data, now: Double = Date().timeIntervalSince1970) throws -> AccountQuota {
        guard let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              (root["status"] as? String) == "SUCCESS",
              let command = root["command"] as? [String: Any],
              (command["name"] as? String) == "usage",
              let data = command["data"] as? [String: Any],
              let rawGroups = data["groups"] as? [[String: Any]],
              !rawGroups.isEmpty else {
            throw QuotaError.invalidResponse
        }

        let groups: [QuotaGroup] = rawGroups.compactMap { groupObj in
            guard let name = groupObj["name"] as? String,
                  let rawBuckets = groupObj["buckets"] as? [[String: Any]] else { return nil }
            let buckets: [QuotaBucket] = rawBuckets.compactMap { bucketObj in
                guard let id = bucketObj["id"] as? String,
                      let bucketName = bucketObj["name"] as? String,
                      let window = bucketObj["window"] as? String,
                      let fraction = (bucketObj["remaining_fraction"] as? NSNumber)?.doubleValue else { return nil }
                let resetTime = (bucketObj["reset_time"] as? String).flatMap(Self.parseISO8601)
                return QuotaBucket(id: id, name: bucketName, window: window,
                                   remainingFraction: fraction, resetTime: resetTime)
            }
            guard !buckets.isEmpty else { return nil }
            return QuotaGroup(name: name, buckets: buckets)
        }
        guard !groups.isEmpty else { throw QuotaError.invalidResponse }
        return AccountQuota(groups: groups, fetchedAt: now)
    }

    private static func parseISO8601(_ value: String) -> Double? {
        guard let date = isoFractional.date(from: value) ?? isoStandard.date(from: value) else { return nil }
        let seconds = date.timeIntervalSince1970
        return seconds > 0 ? seconds : nil
    }
}

public enum QuotaState: Equatable {
    case idle
    case loading
    case loaded(AccountQuota)
    case failed
}

public enum QuotaError: Error, Equatable {
    case commandFailed
    case timedOut
    case invalidResponse
    case isolationViolated
}

public struct QuotaFetchOutcome: Equatable {
    public let result: Result<AccountQuota, QuotaError>
    public let refreshedRaw: Data?

    public init(result: Result<AccountQuota, QuotaError>, refreshedRaw: Data? = nil) {
        self.result = result
        self.refreshedRaw = refreshedRaw
    }
}

public enum QuotaFetcher {
    private static let tempPrefix = "agyswitch-quota-"
    private static let relativeAuthPath = ".gemini/antigravity-cli/antigravity-oauth-token"
    private static let maxStdoutBytes = 2 * 1024 * 1024

    /// Sweeps any leftover temp directories from a previous crash or forced exit.
    public static func cleanupStaleTempDirectories(in directory: URL = FileManager.default.temporaryDirectory) {
        let files = FileManager.default
        guard let entries = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for url in entries where url.lastPathComponent.hasPrefix(tempPrefix) {
            try? files.removeItem(at: url)
        }
    }

    /// Runs the official `agy -p /usage --output-format json` binary for a single account.
    /// For non-active accounts, isolates credentials in a private temp HOME with SSH_TTY set
    /// so `agy` uses its file backend without touching the live macOS Keychain login.
    /// Always reads back any rotated credential before cleanup, even on command/parse failure.
    public static func fetch(executable: URL, email: String, rawCredential: Data, isActive: Bool,
                             timeout: TimeInterval = 25,
                             now: () -> Double = { Date().timeIntervalSince1970 }) -> QuotaFetchOutcome {
        let files = FileManager.default
        let tempHome = files.temporaryDirectory
            .appendingPathComponent("\(tempPrefix)\(UUID().uuidString)", isDirectory: true)
        var initialJSON: Data?
        var authFileURL: URL?

        if !isActive {
            do {
                let json = try Identity.decodeCredentialJSON(rawCredential)
                initialJSON = json
                try files.createDirectory(at: tempHome, withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
            } catch {
                try? files.removeItem(at: tempHome)
                return QuotaFetchOutcome(result: .failure(.commandFailed))
            }
        }

        defer {
            if !isActive {
                try? files.removeItem(at: tempHome)
            }
        }

        if !isActive, let json = initialJSON {
            let authDir = tempHome.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
            let authFile = tempHome.appendingPathComponent(relativeAuthPath)
            do {
                try files.createDirectory(at: authDir, withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
                guard files.createFile(atPath: authFile.path, contents: json,
                                       attributes: [.posixPermissions: 0o600]) else {
                    return QuotaFetchOutcome(result: .failure(.commandFailed))
                }
                authFileURL = authFile
            } catch {
                return QuotaFetchOutcome(result: .failure(.commandFailed))
            }
        }

        var env: [String: String] = [:]
        let currentEnv = ProcessInfo.processInfo.environment
        let passthrough = ["LANG", "LC_ALL", "TMPDIR", "USER", "LOGNAME", "SHELL",
                           "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy"]
        for key in passthrough {
            if let value = currentEnv[key] { env[key] = value }
        }
        let defaultPaths = [
            files.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin"
        ]
        let existingPath = currentEnv["PATH"] ?? ""
        let pathParts = (existingPath.isEmpty ? [] : existingPath.split(separator: ":").map(String.init)) + defaultPaths
        var seenPaths = Set<String>()
        env["PATH"] = pathParts.filter { seenPaths.insert($0).inserted }.joined(separator: ":")

        if isActive {
            // Explicitly omit SSH_* so an SSH-launched app still reads macOS Keychain for the active account.
            env["HOME"] = files.homeDirectoryForCurrentUser.path
        } else {
            env["HOME"] = tempHome.path
            env["SSH_TTY"] = "/dev/agyswitch-usage"
        }

        let processResult = runProcess(executable: executable,
                                       arguments: ["-p", "/usage", "--output-format", "json"],
                                       workingDirectory: isActive ? files.temporaryDirectory : tempHome,
                                       environment: env,
                                       timeout: timeout)

        // Always check for a rotated OAuth credential before tempHome is deleted, even if the command failed.
        var refreshedRaw: Data?
        if !isActive, let authFileURL, let initialJSON,
           let afterJSON = try? Data(contentsOf: authFileURL),
           afterJSON != initialJSON,
           let identity = try? Identity.parse(afterJSON),
           identity.email.lowercased() == email.lowercased() {
            refreshedRaw = Identity.encodeKeychainPayload(json: afterJSON, matching: rawCredential)
        }

        switch processResult {
        case let .failure(error):
            return QuotaFetchOutcome(result: .failure(error), refreshedRaw: refreshedRaw)
        case let .success(output):
            do {
                let quota = try AccountQuota.parse(jsonData: output, now: now())
                return QuotaFetchOutcome(result: .success(quota), refreshedRaw: refreshedRaw)
            } catch {
                return QuotaFetchOutcome(result: .failure(.invalidResponse), refreshedRaw: refreshedRaw)
            }
        }
    }

    private static func runProcess(executable: URL, arguments: [String], workingDirectory: URL,
                                   environment: [String: String], timeout: TimeInterval) -> Result<Data, QuotaError> {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.environment = environment
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            return .failure(.commandFailed)
        }

        // Close parent's write ends after launch so EOF arrives as soon as child closes them.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let bufferLock = NSLock()
        var stdoutData = Data()
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading

        stdoutHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            bufferLock.lock()
            if stdoutData.count < maxStdoutBytes {
                let remaining = maxStdoutBytes - stdoutData.count
                stdoutData.append(chunk.prefix(remaining))
            }
            bufferLock.unlock()
        }
        stderrHandle.readabilityHandler = { handle in
            if handle.availableData.isEmpty {
                handle.readabilityHandler = nil
            }
        }

        let timedOut = done.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            process.terminate()
            let exitedAfterTerm = done.wait(timeout: .now() + 2) == .success
            if !exitedAfterTerm && process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 1)
            }
        } else {
            // Brief grace period for any final buffered stdout bytes after process exit,
            // without blocking forever if a background descendant inherited the pipe.
            Thread.sleep(forTimeInterval: 0.05)
        }

        stdoutHandle.readabilityHandler = nil
        stderrHandle.readabilityHandler = nil

        if !timedOut {
            // Drain any remaining readable bytes non-blockingly only if EOF is already signaled;
            // readabilityHandler has already collected available chunks.
        }

        try? stdoutHandle.close()
        try? stderrHandle.close()

        if timedOut {
            return .failure(.timedOut)
        }
        guard process.terminationReason == .exit && process.terminationStatus == 0 else {
            return .failure(.commandFailed)
        }
        bufferLock.lock()
        let resultData = stdoutData
        bufferLock.unlock()
        return .success(resultData)
    }
}
