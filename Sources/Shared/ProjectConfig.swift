import Foundation

/// How a repository's jobs run on a worker (docs/design.md §12.5): `.cgate.json` in the worktree
/// or `projects/<project id>.json` in the app support directory. Unknown fields are an error, so
/// a typo can't silently change what runs.
public struct ProjectConfig: Decodable, Sendable, Equatable {
    public struct Step: Decodable, Sendable, Equatable {
        public var run: String
        /// Worktree-relative files; the step runs again when one of them changes.
        public var inputs: [String]

        enum K: String, CodingKey, CaseIterable { case run, inputs }
        public init(run: String, inputs: [String] = []) { (self.run, self.inputs) = (run, inputs) }
        public init(from decoder: Decoder) throws {
            let c = try decoder.strict(K.self)
            run = try c.decode(String.self, forKey: .run)
            inputs = try c.decodeIfPresent([String].self, forKey: .inputs) ?? []
        }
    }

    public struct Service: Decodable, Sendable, Equatable {
        public var image: String
        public var env: [String: String]
        public var cpus: Double
        public var memoryMB: Int
        public var readyCommand: String?
        /// Arguments after the image: replaces its default command, its entrypoint stays. Empty = none.
        public var command: [String]

        enum K: String, CodingKey, CaseIterable { case image, env, cpus, memory, readyCommand, command }
        public init(image: String, env: [String: String] = [:], cpus: Double = 1, memoryMB: Int = 512,
                    readyCommand: String? = nil, command: [String] = []) {
            self.image = image
            self.env = env
            self.cpus = cpus
            self.memoryMB = memoryMB
            self.readyCommand = readyCommand
            self.command = command
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.strict(K.self)
            let memory = try c.decodeIfPresent(String.self, forKey: .memory) ?? "512m"
            guard let mb = ProjectConfig.megabytes(memory) else {
                throw ProjectConfigError("memory '\(memory)': use e.g. 512m or 1g")
            }
            self.init(image: try c.decode(String.self, forKey: .image),
                      env: try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:],
                      cpus: try c.decodeIfPresent(Double.self, forKey: .cpus) ?? 1, memoryMB: mb,
                      readyCommand: try c.decodeIfPresent(String.self, forKey: .readyCommand),
                      command: try c.decodeIfPresent([String].self, forKey: .command) ?? [])
        }
    }

    /// false = local-only project.
    public var offload = true
    public var image: String?
    /// Relative to the folder of the config file it is in, and never outside it. Built without a context.
    public var dockerfile: String?
    public var setup: [Step] = []
    public var before: [String] = []
    public var env: [String: String] = [:]
    /// Name → path in the container (absolute, or relative to the worktree).
    public var caches: [String: String] = [:]
    public var services: [String: Service] = [:]
    /// Worktree-relative paths fetched after the run.
    public var artifacts: [String] = []
    /// false = env files that git ignores stay on the Mac, and copies of earlier runs are deleted.
    public var envFiles = true

    enum K: String, CodingKey, CaseIterable {
        case offload, image, dockerfile, setup, before, env, caches, services, artifacts, envFiles
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.strict(K.self)
        offload = try c.decodeIfPresent(Bool.self, forKey: .offload) ?? true
        image = try c.decodeIfPresent(String.self, forKey: .image)
        dockerfile = try c.decodeIfPresent(String.self, forKey: .dockerfile)
        setup = try c.decodeIfPresent([Step].self, forKey: .setup) ?? []
        before = try c.decodeIfPresent([String].self, forKey: .before) ?? []
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        caches = try c.decodeIfPresent([String: String].self, forKey: .caches) ?? [:]
        services = try c.decodeIfPresent([String: Service].self, forKey: .services) ?? [:]
        artifacts = try c.decodeIfPresent([String].self, forKey: .artifacts) ?? []
        envFiles = try c.decodeIfPresent(Bool.self, forKey: .envFiles) ?? true
    }

    public static func parse(_ data: Data) throws -> ProjectConfig {
        let c: ProjectConfig
        do {
            c = try JSONDecoder().decode(ProjectConfig.self, from: data)
        } catch let e as ProjectConfigError {
            throw e
        } catch DecodingError.keyNotFound(let k, _) {
            throw ProjectConfigError("'\(k.stringValue)' is missing")
        } catch DecodingError.typeMismatch(_, let ctx), DecodingError.valueNotFound(_, let ctx) {
            throw ProjectConfigError("wrong type at '\(ctx.codingPath.map(\.stringValue).joined(separator: "."))'")
        } catch {
            throw ProjectConfigError("not valid JSON")
        }
        try c.validate()
        return c
    }

    public func validate() throws {
        guard offload else { return }
        guard (image == nil) != (dockerfile == nil) else { throw ProjectConfigError("set either image or dockerfile") }
        if let d = dockerfile, !Self.isInside(d) {
            throw ProjectConfigError("dockerfile '\(d)' must be a path inside the folder of the config file")
        }
        for i in [image].compactMap({ $0 }) + services.values.map(\.image) where !Self.isImage(i) {
            throw ProjectConfigError("invalid image '\(i)'")
        }
        for n in Array(caches.keys) + Array(services.keys) where !OffloadNames.isSafe(n) {
            throw ProjectConfigError("invalid name '\(n)'")
        }
        for k in Array(env.keys) + services.values.flatMap(\.env.keys)
        where k.range(of: #"\A[A-Za-z_][A-Za-z0-9_]*\z"#, options: .regularExpression) == nil {
            throw ProjectConfigError("invalid variable name '\(k)'")
        }
        for p in artifacts + setup.flatMap(\.inputs) where !Self.isInside(p) {
            throw ProjectConfigError("'\(p)' must be a path inside the worktree")
        }
        for p in caches.values where !Self.isInside(ByteText.after("/", in: p) ?? p) {
            throw ProjectConfigError("invalid cache path '\(p)'")
        }
        for (n, s) in services where !(s.cpus.isFinite && s.cpus >= 0.1) || s.memoryMB < 16 {
            throw ProjectConfigError("service \(n): cpus or memory too small")
        }
        for (n, s) in services where s.command.contains(where: { ByteText.contains($0, anyOf: "\0") }) {
            throw ProjectConfigError("service \(n): command contains a NUL character")
        }
    }

    static func isImage(_ s: String) -> Bool {
        s.utf8.count <= 300 && s.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._/:@-]*\z"#, options: .regularExpression) != nil
    }

    /// Relative, not empty, without `.`/`..`/empty components.
    static func isInside(_ p: String) -> Bool {
        !ByteText.contains(p, anyOf: "\0\n") && ByteText.components(p).allSatisfy { !["", ".", ".."].contains($0) }
    }

    /// `512m`, `1g`, `1.5g`.
    static func megabytes(_ s: String) -> Int? {
        guard let unit = s.lowercased().last, "mg".contains(unit), let n = Double(s.dropLast()),
              n.isFinite, n > 0, n < 1_000_000 else { return nil }
        return Int(unit == "g" ? n * 1024 : n)
    }
}

public struct ProjectConfigError: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ d: String) { description = d }
}

private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private extension Decoder {
    func strict<K: CodingKey & CaseIterable>(_: K.Type) throws -> KeyedDecodingContainer<K> {
        let known = Set(K.allCases.map(\.stringValue))
        for k in try container(keyedBy: AnyKey.self).allKeys where !known.contains(k.stringValue) {
            throw ProjectConfigError("unknown field '\(k.stringValue)'")
        }
        return try container(keyedBy: K.self)
    }
}

/// `cgate offload never`: no offers for this project (`projects/<id>.answer.json`). Its own file,
/// so it works next to a committed `.cgate.json` and nobody rewrites the settings.
public struct ProjectAnswer: Codable, Sendable, Equatable {
    public var never: Bool
    public var reason: String?
    public init(never: Bool, reason: String? = nil) { (self.never, self.reason) = (never, reason) }
}
