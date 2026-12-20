import CryptoKit
import Foundation

// MARK: - Offload settings (offload.json, docs/design.md §12)

/// A limit that can be switched off.
public struct OffloadLimit: Codable, Sendable, Equatable {
    public var on: Bool
    public var value: Double

    public init(on: Bool = true, value: Double) {
        self.on = on
        self.value = value
    }
}

/// When a worker may take a job: all enabled limits must hold. `cpuPercent` is enforced from M2 on.
public struct WorkerAvailability: Codable, Sendable, Equatable {
    /// CPU below, percent.
    public var cpuPercent: OffloadLimit
    /// Available RAM at least, GB.
    public var ramGB: OffloadLimit
    /// Free disk at least, GB.
    public var diskGB: OffloadLimit

    public init(cpuPercent: OffloadLimit = .init(value: 70), ramGB: OffloadLimit = .init(value: 1),
                diskGB: OffloadLimit = .init(value: 8)) {
        self.cpuPercent = cpuPercent
        self.ramGB = ramGB
        self.diskGB = diskGB
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = WorkerAvailability()
        cpuPercent = try c.decodeIfPresent(OffloadLimit.self, forKey: .cpuPercent) ?? d.cpuPercent
        ramGB = try c.decodeIfPresent(OffloadLimit.self, forKey: .ramGB) ?? d.ramGB
        diskGB = try c.decodeIfPresent(OffloadLimit.self, forKey: .diskGB) ?? d.diskGB
    }
}

/// A machine that runs jobs for this Mac over SSH.
public struct Worker: Codable, Sendable, Equatable {
    public var name: String
    /// Host or alias from the user's SSH config, optionally `user@host`.
    public var sshHost: String
    public var enabled: Bool
    public var slots: Int
    /// Limits per job, services included.
    public var cpus: Double
    public var memoryGB: Double
    public var availability: WorkerAvailability

    public init(name: String, sshHost: String? = nil, enabled: Bool = true, slots: Int = 1,
                cpus: Double = 6, memoryGB: Double = 4, availability: WorkerAvailability = .init()) {
        self.name = name
        self.sshHost = sshHost ?? name
        self.enabled = enabled
        self.slots = slots
        self.cpus = cpus
        self.memoryGB = memoryGB
        self.availability = availability
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decode(String.self, forKey: .name)
        let d = Worker(name: name)
        self.init(name: name,
                  sshHost: try c.decodeIfPresent(String.self, forKey: .sshHost),
                  enabled: try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled,
                  slots: try c.decodeIfPresent(Int.self, forKey: .slots) ?? d.slots,
                  cpus: try c.decodeIfPresent(Double.self, forKey: .cpus) ?? d.cpus,
                  memoryGB: try c.decodeIfPresent(Double.self, forKey: .memoryGB) ?? d.memoryGB,
                  availability: try c.decodeIfPresent(WorkerAvailability.self, forKey: .availability) ?? d.availability)
    }

    /// nil if usable. Name and host end up on ssh/rsync command lines: plain characters only,
    /// never a leading `-`.
    public var problem: String? {
        if !OffloadNames.isSafe(name) { return "invalid worker name" }
        let host = sshHost.split(separator: "@", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(host.count), host.allSatisfy(OffloadNames.isSafe) else { return "invalid SSH host" }
        guard cpus.isFinite, cpus >= 0.1, cpus <= 1024 else { return "cpus must be at least 0.1" }
        guard memoryGB.isFinite, memoryGB >= 0.25, memoryGB <= 4096 else { return "memoryGB must be at least 0.25" }
        return nil
    }
}

public struct OffloadSettings: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var workers: [Worker]
    public var envPatterns: [String]

    public init(enabled: Bool = true, workers: [Worker] = [],
                envPatterns: [String] = Defaults.offloadEnvPatterns) {
        self.enabled = enabled
        self.workers = workers
        self.envPatterns = envPatterns
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        workers = try c.decodeIfPresent([Worker].self, forKey: .workers) ?? []
        envPatterns = try c.decodeIfPresent([String].self, forKey: .envPatterns) ?? Defaults.offloadEnvPatterns
    }

    /// Missing file = no workers.
    public static func load(path: String) throws -> OffloadSettings {
        guard FileManager.default.fileExists(atPath: path) else { return OffloadSettings() }
        return try JSONDecoder().decode(OffloadSettings.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }
}

/// Reply of `offloadStatus`.
public struct OffloadStatus: Codable, Sendable, Equatable {
    public var settings: OffloadSettings
    /// offload.json could not be read.
    public var problem: String?
    public var leases: [Lease]

    public init(settings: OffloadSettings, problem: String? = nil, leases: [Lease] = []) {
        self.settings = settings
        self.problem = problem
        self.leases = leases
    }
}

// MARK: - Names

public enum OffloadNames {
    /// `[A-Za-z0-9][A-Za-z0-9._-]{0,99}`: safe as a path component, option value and shell word.
    public static func isSafe(_ s: String) -> Bool {
        s.utf8.count <= 100 && s.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]*\z"#, options: .regularExpression) != nil
    }

    /// `name` reduced to safe characters, plus 8 hex digits identifying `path`.
    public static func id(name: String, path: String) -> String {
        var n = String(name.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "-" }.prefix(48))
        while let f = n.first, !(f.isLetter || f.isNumber) { n.removeFirst() }
        return (n.isEmpty ? "project" : n) + "-" + sha256(Data(path.utf8)).prefix(8)
    }

    public static func sha256(_ d: Data) -> String {
        SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }
}
