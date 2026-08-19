import Foundation

public enum LayearPaths {
    public static var stateDir: URL { base(env: "LAYEAR_STATE_DIR", fallback: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("layear")) }
    public static var configDir: URL { base(env: "LAYEAR_CONFIG_DIR", fallback: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/layear")) }
    public static var defaultNotesDir: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("layear/notes") }
    public static var appleRecordingsDir: URL { base(env: "LAYEAR_APPLE_DIR", fallback: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings")) }
    public static var stateDBURL: URL { stateDir.appendingPathComponent("state.db") }
    public static var artifactsDir: URL { stateDir.appendingPathComponent("artifacts") }
    private static func base(env: String, fallback: URL) -> URL {
        if let v = ProcessInfo.processInfo.environment[env], !v.isEmpty { return URL(fileURLWithPath: (v as NSString).expandingTildeInPath) }
        return fallback
    }
}
