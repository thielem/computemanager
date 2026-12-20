import Foundation

/// Filesystem locations shared by all binaries.
///
/// Shared by app, fand and cgate; change all users together. Env overrides exist for tests and E2E only.
public enum Paths {
    /// Env var overriding the fand socket path.
    public static let fandSocketEnv = "COMPUTEMANAGER_FAND_SOCK"
    /// Env var overriding the gate socket path.
    public static let gateSocketEnv = "COMPUTEMANAGER_GATE_SOCK"

    /// Root-owned directory (0755) holding the fand socket.
    public static let fandSocketDirectory = "/var/run/computemanager"
    /// fand socket. Owner root; access restricted by peer UID check (FAN-9).
    public static let defaultFandSocket = "/var/run/computemanager/fand.sock"

    /// Env var overriding the app support directory (gate.json, offload.json, projects/).
    public static let supportDirEnv = "COMPUTEMANAGER_SUPPORT_DIR"
    /// Env var overriding the directory for fetched artifacts.
    public static let artifactsDirEnv = "COMPUTEMANAGER_ARTIFACTS_DIR"

    /// Per-user app support directory.
    public static var appSupportDirectory: String {
        ProcessInfo.processInfo.environment[supportDirEnv] ?? home + "/Library/Application Support/ComputeManager"
    }

    /// Workers and offload settings (docs/design.md §12.7).
    public static var offloadFile: String { appSupportDirectory + "/offload.json" }

    /// Per-repository offload configs and answers (`<project id>.json`, `<project id>.answer.json`).
    public static var offloadProjectsDirectory: String { appSupportDirectory + "/projects" }

    /// Artifacts fetched from workers, one directory per job.
    public static var artifactsDirectory: String {
        ProcessInfo.processInfo.environment[artifactsDirEnv] ?? home + "/Library/Caches/ComputeManager/artifacts"
    }

    /// Gate socket (mode 0600), served by the app (GateCore).
    public static var defaultGateSocket: String { appSupportDirectory + "/gate.sock" }

    /// Log directory.
    public static var logDirectory: String { home + "/Library/Logs/ComputeManager" }

    /// cgate appends here when the app is unreachable (GATE-11).
    public static var cgateFallbackLog: String { logDirectory + "/cgate-fallback.log" }

    /// Effective fand socket path (env override or default).
    public static var fandSocket: String {
        ProcessInfo.processInfo.environment[fandSocketEnv] ?? defaultFandSocket
    }

    /// Effective gate socket path (env override or default).
    public static var gateSocket: String {
        ProcessInfo.processInfo.environment[gateSocketEnv] ?? defaultGateSocket
    }

    private static var home: String { FileManager.default.homeDirectoryForCurrentUser.path }
}

/// Claude Code messaging socket (secondary notice channel, AGENT-10; see docs/design.md §10).
/// Socket: `/tmp/cc-socks/<claude-pid>.sock`. NDJSON, first line
/// `{"type":"auth","token":"<token>"}`, then `{"type":"user","message":{"role":"user","content":"<text>"}}`.
/// Reaches idle sessions too. Never log the token.
public enum ClaudeMessaging {
    public static let socketEnv = "CLAUDE_CODE_MESSAGING_SOCKET"
    public static let tokenEnv = "CLAUDE_CODE_MESSAGING_TOKEN"
}

/// Identifiers used by packaging and the plugin.
public enum Identifiers {
    public static let appBundleID = "com.moritzthiele.cgate"
    public static let fandLabel = "com.moritzthiele.cgate.fand"
    public static let pluginName = "compute-gate"
}
