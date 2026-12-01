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
        return Int((max(0, min(1, remainingFraction)) * 100).rounded())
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
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        guard let date = fractional.date(from: value) ?? standard.date(from: value) else { return nil }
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
    case agyNotFound
    case commandFailed
    case timedOut
    case invalidResponse
}

public struct QuotaFetchResult: Equatable {
    public let quota: AccountQuota
    public let refreshedRaw: Data?
}

public enum QuotaFetcher {
    private static let relativeAuthPath = ".gemini/antigravity-cli/antigravity-oauth-token"

    /// Runs the official `agy -p /usage --output-format json` binary for a single account.
    /// For non-active accounts, isolates credentials in a private temp HOME with SSH_TTY set
    /// so `agy` uses its file backend without touching the live macOS Keychain login.
    public static func fetch(executable: URL, email: String, rawCredential: Data, isActive: Bool,
                             timeout: TimeInterval = 25,
                             now: () -> Double = { Date().timeIntervalSince1970 }) throws -> QuotaFetchResult {
        let files = FileManager.default
        let tempHome = files.temporaryDirectory
            .appendingPathComponent("agyswitch-quota-\(UUID().uuidString)", isDirectory: true)
        var initialJSON: Data?
        var authFileURL: URL?

        if !isActive {
            let json = try Identity.decodeCredentialJSON(rawCredential)
            initialJSON = json
            try files.createDirectory(at: tempHome, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            let authDir = tempHome.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
            try files.createDirectory(at: authDir, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            let authFile = tempHome.appendingPathComponent(relativeAuthPath)
            guard files.createFile(atPath: authFile.path, contents: json,
                                   attributes: [.posixPermissions: 0o600]) else {
                try? files.removeItem(at: tempHome)
                throw QuotaError.commandFailed
            }
            authFileURL = authFile
        }

        defer {
            if !isActive {
                try? files.removeItem(at: tempHome)
            }
        }

        var env: [String: String] = [:]
        let currentEnv = ProcessInfo.processInfo.environment
        for key in ["PATH", "LANG", "LC_ALL", "TMPDIR"] {
            if let value = currentEnv[key] { env[key] = value }
        }
        if isActive {
            env["HOME"] = files.homeDirectoryForCurrentUser.path
            for key in ["SSH_TTY", "SSH_CLIENT", "SSH_CONNECTION"] {
                if let value = currentEnv[key] { env[key] = value }
            }
        } else {
            env["HOME"] = tempHome.path
            env["SSH_TTY"] = "/dev/agyswitch-usage"
        }

        let output = try runProcess(executable: executable,
                                    arguments: ["-p", "/usage", "--output-format", "json"],
                                    workingDirectory: isActive ? files.temporaryDirectory : tempHome,
                                    environment: env,
                                    timeout: timeout)

        var refreshedRaw: Data?
        if !isActive, let authFileURL, let initialJSON,
           let afterJSON = try? Data(contentsOf: authFileURL),
           afterJSON != initialJSON,
           let identity = try? Identity.parse(afterJSON),
           identity.email.lowercased() == email.lowercased() {
            refreshedRaw = Identity.encodeKeychainPayload(json: afterJSON, matching: rawCredential)
        }

        let quota = try AccountQuota.parse(jsonData: output, now: now())
        return QuotaFetchResult(quota: quota, refreshedRaw: refreshedRaw)
    }

    private static func runProcess(executable: URL, arguments: [String], workingDirectory: URL,
                                   environment: [String: String], timeout: TimeInterval) throws -> Data {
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

        var stdoutData = Data()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            _ = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.closeFile()
            stderrPipe.fileHandleForReading.closeFile()
            throw QuotaError.commandFailed
        }

        let timedOut = done.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 2)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            readGroup.wait()
            throw QuotaError.timedOut
        }

        readGroup.wait()
        guard process.terminationStatus == 0 else {
            throw QuotaError.commandFailed
        }
        return stdoutData
    }
}
