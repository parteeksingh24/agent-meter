import Darwin
import Foundation
import GRDB

public struct AgentMeterStorage {
    public static let bundleIdentifier = "io.github.parteeksingh24.AgentMeter"
    public static let devBundleIdentifier = bundleIdentifier + ".dev"
    private let applicationSupport: URL
    public let isDevelopment: Bool

    public init(applicationSupport: URL, isDevelopment: Bool = false) {
        self.applicationSupport = applicationSupport
        self.isDevelopment = isDevelopment
    }

    private var directory: URL {
        applicationSupport.appendingPathComponent(isDevelopment ? Self.devBundleIdentifier : Self.bundleIdentifier, isDirectory: true)
    }
    public var databaseURL: URL { directory.appendingPathComponent("usage.sqlite") }
    public var accountsURL: URL { directory.appendingPathComponent("accounts.json") }
    /// Pruned models.dev pricing cache, beside the database so dev builds stay isolated
    public var modelPricingURL: URL { directory.appendingPathComponent("model-pricing-cache.json") }
    /// Where earlier builds kept the Codex homes. `accounts.json` fills from it once
    public var catalogURL: URL { directory.appendingPathComponent(Self.codexCatalogName) }
    static let codexCatalogName = "codex-instances.json"

    /// `defaults` writes the new domain by name, because a suite named after the app's own bundle ID does not work
    public func migrateFromAgentTray(defaults: UserDefaults = .standard, oldDefaultsDomain: String = "com.agentuity.AgentTray",
                                     defaultsDomain: String = Self.bundleIdentifier) throws {
        guard !isDevelopment else { return }
        let migrated = "AgentTray.didMigrateTrayPreferences"
        var current = defaults.persistentDomain(forName: defaultsDomain) ?? [:]
        if current[migrated] == nil,
           let old = UserDefaults(suiteName: oldDefaultsDomain)?.persistentDomain(forName: oldDefaultsDomain) {
            for (key, value) in old where key.hasPrefix("AgentTray.") && current[key] == nil {
                current[key] = value
            }
            current[migrated] = true
            defaults.setPersistentDomain(current, forName: defaultsDomain)
        }

        let oldDirectory = applicationSupport.appendingPathComponent("Agent Tray", isDirectory: true)
        try publish(databaseURL, from: oldDirectory, copy: Self.backup)
        try publish(catalogURL, from: oldDirectory) { source, temporary in
            try Data(contentsOf: source).write(to: temporary)
        }
    }

    private func publish(_ destination: URL, from oldDirectory: URL, copy: (URL, URL) throws -> Void) throws {
        let source = oldDirectory.appendingPathComponent(destination.lastPathComponent)
        guard try !Self.exists(destination), try Self.exists(source) else { return }

        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: destination, create: true)
        defer { try? files.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent(destination.lastPathComponent)
        try copy(source, temporary)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            if code != EEXIST { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        }
    }

    private static func exists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        let code = errno
        if code == ENOENT { return false }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    private static func backup(from oldURL: URL, to temporaryURL: URL) throws {
        var configuration = Configuration()
        configuration.readonly = true
        configuration.busyMode = .timeout(5)
        let source = try DatabaseQueue(path: oldURL.path, configuration: configuration)
        defer { try? source.close() }
        let destination = try DatabaseQueue(path: temporaryURL.path)
        try source.backup(to: destination)
        // The published file must stand alone even when the source uses WAL
        try destination.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA journal_mode = DELETE")
        }
        try destination.close()
    }
}
