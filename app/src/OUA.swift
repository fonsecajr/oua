import Cocoa
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Models

struct AppEntry: Identifiable, Hashable {
    let id: String                  // normalized lowercase bundle filename (e.g. "affinity.app")
    let bundleName: String          // actual filename (e.g. "Affinity.app")
    let displayName: String         // display name (e.g. "Affinity")
    let appPath: String?            // path on disk if installed
    let isSystemProtected: Bool     // macOS System apps + Utilities + Safari + OUA (always locked)
    let isArchived: Bool            // placeholder stub in /Applications
    let isUploadingToICloud: Bool   // true when offloaded .zip still holds local SSD blocks
    let needsApproval: Bool         // true when background Auto-Offload skipped due to admin ownership
    var isEligible: Bool            // opt-in: user allowed this app to be offloaded
    var sizeBytes: Int64            // size in bytes (from du -sk or archived-registry.tsv)
    var isRunning: Bool             // currently open in macOS
}

enum FilterMode: String, CaseIterable, Identifiable {
    case all = "All"
    case eligible = "Eligible"
    case inICloud = "In iCloud"
    case keepOnMac = "Keep on Mac"

    var id: String { rawValue }
}

enum SortMode: String, CaseIterable, Identifiable {
    case name = "Name"
    case size = "Largest"

    var id: String { rawValue }
}

enum BannerKind {
    case info
    case success
    case warning
    case error
}

final class SyncLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ newLines: [String]) {
        lock.withLock {
            lines.append(contentsOf: newLines)
        }
    }

    func snapshot() -> [String] {
        lock.withLock {
            lines
        }
    }
}

// MARK: - Store

@MainActor
final class ArchiverStore: ObservableObject {
    @Published var entries: [AppEntry] = []
    @Published var selectedAppIds: Set<String> = []
    @Published var searchText: String = ""
    @Published var filterMode: FilterMode = .all
    @Published var sortMode: SortMode = .name

    @Published var autoOffloadDays: Int = 90
    @Published var autoScheduleEnabled: Bool = false
    @Published var finderQuickActionEnabled: Bool = false
    @Published var isICloudAvailable: Bool = true

    // Operation progress & top banner
    @Published var busyAppId: String? = nil
    @Published var isBatchRunning: Bool = false
    @Published var progressCurrent: Int = 0
    @Published var progressTotal: Int = 0
    @Published var progressText: String = ""

    @Published var bannerKind: BannerKind? = nil
    @Published var bannerTitle: String = ""
    @Published var bannerDetails: [String] = []
    @Published var showingDetailsSheet: Bool = false

    static let allowedDays: [Int] = [1, 7, 30, 90]

    let stateDir: URL
    let eligibleListURL: URL
    let settingsURL: URL
    let registryURL: URL
    let needsApprovalURL: URL
    let launchAgentURL: URL
    let quickActionURL: URL
    let engineScriptPath: String
    private var preservedCustomSettings: [String: String] = [:]
    private var isBackgroundEvictRunning: Bool = false
    private var lastEvictAttempt: Date = .distantPast
    var onOpenSettings: (() -> Void)?

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file // base 1000, matching macOS Finder
        f.allowedUnits = [.useMB, .useGB, .useTB]
        f.isAdaptive = true
        return f
    }()

    private static let alwaysProtectedNames: Set<String> = [
        "safari.app", "oua.app", "app store.app", "automator.app", "books.app",
        "calculator.app", "calendar.app", "chess.app", "clock.app", "contacts.app",
        "dictionary.app", "facetime.app", "findmy.app", "font book.app", "freeform.app",
        "home.app", "image capture.app", "image playground.app", "journal.app",
        "launchpad.app", "mail.app", "maps.app", "messages.app", "mission control.app",
        "music.app", "news.app", "notes.app", "passwords.app", "photo booth.app",
        "photos.app", "podcasts.app", "preview.app", "quicktime player.app",
        "reminders.app", "shortcuts.app", "siri.app", "stickies.app", "stocks.app",
        "system settings.app", "textedit.app", "time machine.app", "tips.app",
        "tv.app", "voice memos.app", "weather.app"
    ]

    init() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        self.stateDir = home
            .appendingPathComponent("Library/Application Support/OUA", isDirectory: true)
        self.eligibleListURL = stateDir.appendingPathComponent("eligible-apps.txt")
        self.settingsURL = stateDir.appendingPathComponent("settings.env")
        self.registryURL = stateDir.appendingPathComponent("archived-registry.tsv")
        self.needsApprovalURL = stateDir.appendingPathComponent("needs-approval.txt")
        self.launchAgentURL = home
            .appendingPathComponent("Library/LaunchAgents/com.fonsecajr.oua.auto-offload.plist")
        self.quickActionURL = home
            .appendingPathComponent("Library/Services/Offload with OUA.workflow", isDirectory: true)

        if let resPath = Bundle.main.resourcePath {
            self.engineScriptPath = (resPath as NSString).appendingPathComponent("oua-engine.sh")
        } else {
            self.engineScriptPath = "/Applications/OUA.app/Contents/Resources/oua-engine.sh"
        }

        try? fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let icloudRoot = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs").path
        self.isICloudAvailable = fm.fileExists(atPath: icloudRoot)
        self.autoScheduleEnabled = fm.fileExists(atPath: launchAgentURL.path)
        self.finderQuickActionEnabled = fm.fileExists(atPath: quickActionURL.path)

        loadSettings()
        reload()
    }

    var isBusy: Bool {
        isBatchRunning || busyAppId != nil
    }

    // MARK: - Computed Views & Storage Hero Metrics

    var filteredEntries: [AppEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = entries.filter { item in
            switch filterMode {
            case .all:
                if item.isSystemProtected, let p = item.appPath, p.hasPrefix("/System/"), q.isEmpty {
                    return false
                }
            case .eligible:
                if !item.isEligible || item.isArchived || item.isSystemProtected { return false }
            case .inICloud:
                if !item.isArchived { return false }
            case .keepOnMac:
                if item.isEligible || item.isArchived { return false }
            }
            if !q.isEmpty {
                return item.displayName.lowercased().contains(q)
                    || item.bundleName.lowercased().contains(q)
            }
            return true
        }

        switch sortMode {
        case .name:
            return filtered.sorted {
                $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
        case .size:
            return filtered.sorted {
                if $0.sizeBytes != $1.sizeBytes { return $0.sizeBytes > $1.sizeBytes }
                return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
        }
    }

    var eligibleLocalCount: Int {
        entries.filter { $0.isEligible && !$0.isArchived && !$0.isSystemProtected && $0.appPath != nil }.count
    }

    var archivedCount: Int {
        entries.filter { $0.isArchived }.count
    }

    var uploadingCount: Int {
        entries.filter { $0.isArchived && $0.isUploadingToICloud }.count
    }

    /// Bytes genuinely freed from the local SSD (offloaded AND evicted from iCloud local cache).
    var freedBytes: Int64 {
        entries
            .filter { $0.isArchived && !$0.isUploadingToICloud }
            .reduce(0) { $0 + $1.sizeBytes }
    }

    /// Bytes currently eligible to be offloaded on the next run.
    var potentialOffloadBytes: Int64 {
        entries
            .filter { $0.isEligible && !$0.isArchived && !$0.isSystemProtected && $0.appPath != nil }
            .reduce(0) { $0 + $1.sizeBytes }
    }

    var selectedEntries: [AppEntry] {
        entries.filter { selectedAppIds.contains($0.id) }
    }

    var autoOffloadSummary: String {
        if autoScheduleEnabled {
            let dayWord = autoOffloadDays == 1 ? "1 day" : "\(autoOffloadDays) days"
            return "Auto-Offload: After \(dayWord)"
        }
        return "Auto-Offload: Off"
    }

    func dayLabel(_ days: Int) -> String {
        days == 1 ? "1 day" : "\(days) days"
    }

    func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        if bytes < 1_000_000 { return "< 1 MB" }
        return Self.byteFormatter.string(fromByteCount: bytes)
    }

    func setBanner(_ kind: BannerKind, title: String, details: [String] = []) {
        self.bannerKind = kind
        self.bannerTitle = title
        self.bannerDetails = details
    }

    func clearBanner() {
        self.bannerKind = nil
        self.bannerTitle = ""
        self.bannerDetails = []
    }

    func openICloudSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preferences.AppleIDPrefPane") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Settings Persistence

    func loadSettings() {
        preservedCustomSettings = [:]
        guard let content = try? String(contentsOf: settingsURL, encoding: .utf8) else {
            autoOffloadDays = 90
            return
        }
        var foundDays = 90
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            let val = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if key == "AUTO_OFFLOAD_DAYS", let d = Int(val), Self.allowedDays.contains(d) {
                foundDays = d
            } else if !key.isEmpty {
                preservedCustomSettings[key] = val
            }
        }
        autoOffloadDays = foundDays
    }

    func setAutoOffloadDays(_ days: Int) {
        guard Self.allowedDays.contains(days) else { return }
        autoOffloadDays = days
        var lines: [String] = [
            "# OUA (Offload Unused Apps) settings",
            "AUTO_OFFLOAD_DAYS=\(days)"
        ]
        for (k, v) in preservedCustomSettings.sorted(by: { $0.key < $1.key }) {
            lines.append("\(k)=\(v)")
        }
        let text = lines.joined(separator: "\n") + "\n"
        do {
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            try text.write(to: settingsURL, atomically: true, encoding: .utf8)
            setBanner(.info, title: "Auto-offload delay set to \(dayLabel(days)) of inactivity.")
        } catch {
            setBanner(.error, title: "Failed to save setting: \(error.localizedDescription)")
        }
    }

    func setAutoSchedule(_ enabled: Bool) {
        let fm = FileManager.default
        let uid = getuid()
        let plistPath = launchAgentURL.path
        let logsDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs", isDirectory: true)
        try? fm.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.createDirectory(at: logsDir, withIntermediateDirectories: true)

        if enabled {
            let enginePath = fm.fileExists(atPath: "/Applications/OUA.app/Contents/Resources/oua-engine.sh")
                ? "/Applications/OUA.app/Contents/Resources/oua-engine.sh"
                : engineScriptPath
            let plistContent = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.fonsecajr.oua.auto-offload</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>\(enginePath)</string>
    <string>auto</string>
    <string>--startup-delay</string>
    <string>60</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>StartInterval</key>
  <integer>3600</integer>
  <key>ProcessType</key>
  <string>Background</string>
  <key>LowPriorityIO</key>
  <true/>
  <key>Nice</key>
  <integer>10</integer>
  <key>StandardOutPath</key>
  <string>\(logsDir.appendingPathComponent("oua-auto-offload.log").path)</string>
  <key>StandardErrorPath</key>
  <string>\(logsDir.appendingPathComponent("oua-auto-offload.error.log").path)</string>
</dict>
</plist>
"""
            do {
                try plistContent.write(to: launchAgentURL, atomically: true, encoding: .utf8)
                runLaunchctl(["bootout", "gui/\(uid)", plistPath])
                runLaunchctl(["bootstrap", "gui/\(uid)", plistPath])
                autoScheduleEnabled = true
                setBanner(.success, title: "Auto-Offload enabled (checks at startup and every hour).")
            } catch {
                autoScheduleEnabled = false
                setBanner(.error, title: "Failed to enable Auto-Offload: \(error.localizedDescription)")
            }
        } else {
            runLaunchctl(["bootout", "gui/\(uid)", plistPath])
            try? fm.removeItem(at: launchAgentURL)
            autoScheduleEnabled = false
            setBanner(.info, title: "Auto-Offload disabled.")
        }
    }

    private func runLaunchctl(_ args: [String]) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    func setFinderQuickAction(_ enabled: Bool) {
        let fm = FileManager.default
        let servicesDir = quickActionURL.deletingLastPathComponent()
        let contentsDir = quickActionURL.appendingPathComponent("Contents", isDirectory: true)

        if enabled {
            let enginePath = fm.fileExists(atPath: "/Applications/OUA.app/Contents/Resources/oua-engine.sh")
                ? "/Applications/OUA.app/Contents/Resources/oua-engine.sh"
                : engineScriptPath

            let infoPlist = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>English</string>
  <key>CFBundleIdentifier</key>
  <string>com.fonsecajr.oua.finder-offload-workflow</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Offload with OUA</string>
  <key>CFBundlePackageType</key>
  <string>BNDL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.3.1</string>
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSBackgroundColorName</key>
      <string>background</string>
      <key>NSIconName</key>
      <string>NSActionTemplate</string>
      <key>NSMenuItem</key>
      <dict>
        <key>default</key>
        <string>Offload with OUA</string>
      </dict>
      <key>NSMessage</key>
      <string>runWorkflowAsService</string>
      <key>NSRequiredContext</key>
      <dict>
        <key>NSApplicationIdentifier</key>
        <string>com.apple.finder</string>
      </dict>
      <key>NSSendFileTypes</key>
      <array>
        <string>com.apple.application-bundle</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
"""

            let shellCmd = "/bin/bash \"\(enginePath)\" finder-offload \"$@\""
            let xmlEscapedCmd = shellCmd
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")

            let documentWflow = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>AMApplicationBuild</key>
  <string>521</string>
  <key>AMApplicationVersion</key>
  <string>2.10</string>
  <key>AMDocumentVersion</key>
  <string>2</string>
  <key>actions</key>
  <array>
    <dict>
      <key>action</key>
      <dict>
        <key>AMAccepts</key>
        <dict>
          <key>Container</key>
          <string>List</string>
          <key>Optional</key>
          <true/>
          <key>Types</key>
          <array>
            <string>com.apple.cocoa.path</string>
          </array>
        </dict>
        <key>AMActionVersion</key>
        <string>2.0.3</string>
        <key>AMApplication</key>
        <array>
          <string>Automator</string>
        </array>
        <key>AMParameterProperties</key>
        <dict>
          <key>COMMAND_STRING</key>
          <dict/>
          <key>CheckedForUserDefaultShell</key>
          <dict/>
          <key>inputMethod</key>
          <dict/>
          <key>shell</key>
          <dict/>
          <key>source</key>
          <dict/>
        </dict>
        <key>AMProvides</key>
        <dict>
          <key>Container</key>
          <string>List</string>
          <key>Types</key>
          <array>
            <string>com.apple.cocoa.string</string>
          </array>
        </dict>
        <key>ActionBundlePath</key>
        <string>/System/Library/Automator/Run Shell Script.action</string>
        <key>ActionName</key>
        <string>Run Shell Script</string>
        <key>ActionParameters</key>
        <dict>
          <key>COMMAND_STRING</key>
          <string>\(xmlEscapedCmd)</string>
          <key>CheckedForUserDefaultShell</key>
          <true/>
          <key>inputMethod</key>
          <integer>1</integer>
          <key>shell</key>
          <string>/bin/bash</string>
          <key>source</key>
          <string></string>
        </dict>
        <key>BundleIdentifier</key>
        <string>com.apple.RunShellScript</string>
        <key>CFBundleVersion</key>
        <string>2.0.3</string>
        <key>CanShowSelectedItemsWhenRun</key>
        <false/>
        <key>CanShowWhenRun</key>
        <false/>
        <key>Category</key>
        <array>
          <string>AMCategoryUtilities</string>
        </array>
        <key>Class Name</key>
        <string>RunShellScriptAction</string>
        <key>InputUUID</key>
        <string>B1A2C3D4-1111-4222-8333-444455556666</string>
        <key>Keywords</key>
        <array>
          <string>Shell</string>
          <string>Script</string>
        </array>
        <key>OutputUUID</key>
        <string>C2B3D4E5-2222-4333-8444-555566667777</string>
        <key>UUID</key>
        <string>A0B1C2D3-0000-4111-8222-333344445555</string>
        <key>UnlocalizedApplications</key>
        <array>
          <string>Automator</string>
        </array>
      </dict>
      <key>isViewVisible</key>
      <true/>
    </dict>
  </array>
  <key>connectors</key>
  <dict/>
  <key>workflowMetaData</key>
  <dict>
    <key>processesInput</key>
    <false/>
    <key>serviceApplicationBundleID</key>
    <string>com.apple.finder</string>
    <key>serviceApplicationPath</key>
    <string>/System/Library/CoreServices/Finder.app</string>
    <key>serviceInputTypeIdentifier</key>
    <string>com.apple.Automator.fileSystemObject</string>
    <key>serviceOutputTypeIdentifier</key>
    <string>com.apple.Automator.nothing</string>
    <key>serviceProcessesInput</key>
    <false/>
    <key>systemImageName</key>
    <string>NSActionTemplate</string>
    <key>useAutomaticInputType</key>
    <false/>
    <key>workflowTypeIdentifier</key>
    <string>com.apple.Automator.servicesMenu</string>
  </dict>
</dict>
</plist>
"""
            do {
                try fm.createDirectory(at: servicesDir, withIntermediateDirectories: true)
                try fm.createDirectory(at: contentsDir, withIntermediateDirectories: true)
                try infoPlist.write(to: contentsDir.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
                try documentWflow.write(to: contentsDir.appendingPathComponent("document.wflow"), atomically: true, encoding: .utf8)
                refreshFinderServices()
                finderQuickActionEnabled = true
                setBanner(
                    .success,
                    title: "Finder Quick Action installed.",
                    details: [
                        "To enable it once in macOS:",
                        "1. Open /Applications in Finder.",
                        "2. Right-click any app → Quick Actions → Customize…",
                        "3. Check \"Offload with OUA\"."
                    ]
                )
            } catch {
                finderQuickActionEnabled = false
                setBanner(.error, title: "Failed to install Finder Quick Action: \(error.localizedDescription)")
            }
        } else {
            try? fm.removeItem(at: quickActionURL)
            refreshFinderServices()
            finderQuickActionEnabled = false
            setBanner(.info, title: "Finder Quick Action removed.")
        }
    }

    private func refreshFinderServices() {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/System/Library/CoreServices/pbs")
        proc.arguments = ["-update"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    // MARK: - Helpers & State Parsing (Formats preserved 100%)

    private func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        if lower.hasSuffix(".app") || lower.hasSuffix(".bundle") {
            return lower
        }
        return lower + ".app"
    }

    private func canonicalBundleName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasSuffix(".app") || trimmed.lowercased().hasSuffix(".bundle") {
            return trimmed
        }
        return trimmed + ".app"
    }

    private func isSystemApp(name: String, path: String?) -> Bool {
        if let p = path {
            if p.hasPrefix("/System/") || p.hasPrefix("/Applications/Utilities/") {
                return true
            }
        }
        return Self.alwaysProtectedNames.contains(name.lowercased())
    }

    private func readEligibleMap() -> [String: String] {
        var map: [String: String] = [:]
        guard let content = try? String(contentsOf: eligibleListURL, encoding: .utf8) else {
            return map
        }
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let canonical = canonicalBundleName(trimmed)
            if Self.alwaysProtectedNames.contains(canonical.lowercased()) { continue }
            map[canonical.lowercased()] = canonical
        }
        return map
    }

    private func writeEligibleList() {
        let fm = FileManager.default
        try? fm.createDirectory(at: stateDir, withIntermediateDirectories: true)

        let eligibleNames = entries
            .filter { $0.isEligible && !$0.isSystemProtected }
            .map { $0.bundleName }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

        var lines: [String] = [
            "# Eligible apps that OUA (Offload Unused Apps) is allowed to offload to iCloud Drive.",
            "# System apps are ALWAYS protected by default.",
            "# One app name per line (managed by OUA.app)."
        ]
        lines.append(contentsOf: eligibleNames)
        let text = lines.joined(separator: "\n") + "\n"

        do {
            try text.write(to: eligibleListURL, atomically: true, encoding: .utf8)
        } catch {
            setBanner(.error, title: "Failed to save eligible list: \(error.localizedDescription)")
        }
    }

    private struct ArchivedMeta {
        let sizeBytes: Int64
        let cloudZipPath: String
    }

    private func readArchivedRegistry() -> [String: ArchivedMeta] {
        var map: [String: ArchivedMeta] = [:]
        guard let content = try? String(contentsOf: registryURL, encoding: .utf8) else { return map }
        for line in content.components(separatedBy: .newlines) {
            let cols = line.components(separatedBy: "\t")
            if cols.count >= 4 {
                let key = cols[0].lowercased()
                let zipPath = cols[2]
                let mb = Int64(cols[3]) ?? 0
                // du -sm records MiB (1024*1024)
                map[key] = ArchivedMeta(sizeBytes: mb * 1_048_576, cloudZipPath: zipPath)
            }
        }
        return map
    }

    private func readNeedsApprovalSet() -> Set<String> {
        guard let content = try? String(contentsOf: needsApprovalURL, encoding: .utf8) else { return [] }
        var result = Set<String>()
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { result.insert(trimmed.lowercased()) }
        }
        return result
    }

    private func readCloudZipFromStub(at appPath: String) -> String? {
        let envPath = "\(appPath)/Contents/Resources/archived-meta.env"
        guard let content = try? String(contentsOfFile: envPath, encoding: .utf8) else { return nil }
        for line in content.components(separatedBy: .newlines) {
            if line.hasPrefix("CLOUD_ZIP=") {
                var raw = String(line.dropFirst("CLOUD_ZIP=".count))
                raw = raw.replacingOccurrences(of: "\\ ", with: " ")
                raw = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                return raw
            }
        }
        return nil
    }

    /// Returns true if the archived .zip still occupies physical local SSD blocks (iCloud upload/eviction pending).
    private func isArchiveStillLocal(cloudZipPath: String?) -> Bool {
        guard let path = cloudZipPath, !path.isEmpty else { return false }
        var st = stat()
        if stat(path, &st) == 0 {
            return st.st_blocks > 0
        }
        return false
    }

    func loadSizesAsync() {
        let appPaths: [(id: String, path: String)] = entries.compactMap { entry in
            guard !entry.isArchived, let p = entry.appPath, !p.hasPrefix("/System/") else { return nil }
            return (entry.id, p)
        }
        guard !appPaths.isEmpty else { return }

        Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/du")
            proc.arguments = ["-sk"] + appPaths.map { $0.path }
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard let out = String(data: data, encoding: .utf8) else { return }
                var sizeByPath: [String: Int64] = [:]
                for line in out.components(separatedBy: .newlines) {
                    let parts = line.split(separator: "\t", maxSplits: 1)
                    if parts.count == 2, let kb = Int64(parts[0].trimmingCharacters(in: .whitespaces)) {
                        sizeByPath[String(parts[1])] = kb * 1024
                    }
                }
                let finalSizes = sizeByPath
                await MainActor.run {
                    for idx in self.entries.indices {
                        if let p = self.entries[idx].appPath, let bytes = finalSizes[p], !self.entries[idx].isArchived {
                            self.entries[idx].sizeBytes = bytes
                        }
                    }
                }
            } catch {
                // ignore
            }
        }
    }

    private func runningAppPaths() -> Set<String> {
        var set = Set<String>()
        for app in NSWorkspace.shared.runningApplications {
            if let path = app.bundleURL?.standardizedFileURL.path {
                set.insert(path.lowercased())
            }
        }
        return set
    }

    private func findRunningApp(at path: String) -> NSRunningApplication? {
        let target = URL(fileURLWithPath: path).standardizedFileURL.path.lowercased()
        return NSWorkspace.shared.runningApplications.first {
            $0.bundleURL?.standardizedFileURL.path.lowercased() == target
        }
    }

    func reload() {
        let fm = FileManager.default
        let icloudRoot = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs").path
        self.isICloudAvailable = fm.fileExists(atPath: icloudRoot)
        self.autoScheduleEnabled = fm.fileExists(atPath: launchAgentURL.path)
        self.finderQuickActionEnabled = fm.fileExists(atPath: quickActionURL.path)

        let eligibleMap = readEligibleMap()
        let archivedReg = readArchivedRegistry()
        let needsApprovalSet = readNeedsApprovalSet()
        let runningPaths = runningAppPaths()
        var byKey: [String: AppEntry] = [:]

        // 1. Scan /Applications
        if let items = try? fm.contentsOfDirectory(atPath: "/Applications") {
            for name in items where name.hasSuffix(".app") {
                let fullPath = "/Applications/\(name)"
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue else { continue }

                let key = name.lowercased()
                let stubMarker = "\(fullPath)/Contents/Resources/archived-meta.env"
                let archived = fm.fileExists(atPath: stubMarker)
                let sysProtected = isSystemApp(name: name, path: fullPath)
                let disp = name.replacingOccurrences(of: ".app", with: "")
                let running = !archived && runningPaths.contains(fullPath.lowercased())

                let regMeta = archivedReg[key]
                let zipPath = regMeta?.cloudZipPath ?? (archived ? readCloudZipFromStub(at: fullPath) : nil)
                let stillLocal = archived ? isArchiveStillLocal(cloudZipPath: zipPath) : false

                byKey[key] = AppEntry(
                    id: key,
                    bundleName: name,
                    displayName: disp,
                    appPath: fullPath,
                    isSystemProtected: sysProtected,
                    isArchived: archived,
                    isUploadingToICloud: stillLocal,
                    needsApproval: !archived && needsApprovalSet.contains(key),
                    isEligible: !sysProtected && (archived || eligibleMap[key] != nil),
                    sizeBytes: archived ? (regMeta?.sizeBytes ?? 0) : 0,
                    isRunning: running
                )
            }
        }

        // 2. Scan System & Utilities apps (always locked)
        for dir in ["/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities"] {
            if let items = try? fm.contentsOfDirectory(atPath: dir) {
                for name in items where name.hasSuffix(".app") || name.hasSuffix(".bundle") {
                    let key = name.lowercased()
                    if byKey[key] != nil { continue }
                    let fullPath = "\(dir)/\(name)"
                    let disp = name
                        .replacingOccurrences(of: ".app", with: "")
                        .replacingOccurrences(of: ".bundle", with: "")
                    byKey[key] = AppEntry(
                        id: key,
                        bundleName: name,
                        displayName: disp,
                        appPath: fullPath,
                        isSystemProtected: true,
                        isArchived: false,
                        isUploadingToICloud: false,
                        needsApproval: false,
                        isEligible: false,
                        sizeBytes: 0,
                        isRunning: false
                    )
                }
            }
        }

        // 3. Preserve any eligible entries not currently present in /Applications
        for (key, storedName) in eligibleMap {
            if byKey[key] != nil { continue }
            let cleanDisp = storedName.replacingOccurrences(of: ".app", with: "")
            byKey[key] = AppEntry(
                id: key,
                bundleName: storedName,
                displayName: cleanDisp,
                appPath: nil,
                isSystemProtected: false,
                isArchived: false,
                isUploadingToICloud: false,
                needsApproval: false,
                isEligible: true,
                sizeBytes: 0,
                isRunning: false
            )
        }

        self.entries = byKey.values.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
        // Prune stale selections
        let validIds = Set(self.entries.map { $0.id })
        self.selectedAppIds = self.selectedAppIds.intersection(validIds)

        loadSizesAsync()

        // If any offloaded .zip still occupies local blocks, silently attempt eviction (debounced 60s)
        if uploadingCount > 0 && isICloudAvailable && !isBackgroundEvictRunning
            && Date().timeIntervalSince(lastEvictAttempt) > 60 {
            triggerSilentEvict(showBanner: false)
        }
    }

    func triggerSilentEvict(showBanner: Bool) {
        guard !isBackgroundEvictRunning else { return }
        isBackgroundEvictRunning = true
        lastEvictAttempt = Date()
        let script = engineScriptPath

        Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [script, "evict"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let out = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                await MainActor.run {
                    self.isBackgroundEvictRunning = false
                    if showBanner {
                        self.setBanner(.info, title: out.isEmpty ? "Eviction check completed." : out)
                    }
                    self.reload()
                }
            } catch {
                await MainActor.run {
                    self.isBackgroundEvictRunning = false
                }
            }
        }
    }

    // MARK: - Eligibility & App Selection

    func setEligible(_ entry: AppEntry, _ enabled: Bool) {
        guard !entry.isSystemProtected else { return }
        guard let idx = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[idx].isEligible = enabled
        if !enabled && entries[idx].appPath == nil {
            let removedName = entries[idx].displayName
            entries.remove(at: idx)
            writeEligibleList()
            setBanner(.info, title: "Removed \(removedName) from eligible apps.")
            return
        }
        writeEligibleList()
    }

    func setEligibleForSelection(_ enabled: Bool) {
        for entry in selectedEntries where !entry.isSystemProtected && !entry.isArchived {
            setEligible(entry, enabled)
        }
    }

    func addByName(_ rawName: String) {
        let canonical = canonicalBundleName(rawName)
        let key = normalize(canonical)
        guard !key.isEmpty else { return }

        if isSystemApp(name: canonical, path: nil) {
            let alert = NSAlert()
            alert.messageText = "System App Protected"
            alert.informativeText = "\(canonical) is a protected macOS System app and cannot be offloaded."
            alert.alertStyle = .informational
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }

        if let idx = entries.firstIndex(where: { $0.id == key }) {
            if entries[idx].isSystemProtected {
                setBanner(.warning, title: "\(entries[idx].displayName) is a System app and cannot be offloaded.")
                return
            }
            entries[idx].isEligible = true
            writeEligibleList()
            setBanner(.success, title: "\(entries[idx].displayName) marked as eligible to offload.")
            return
        }

        let fm = FileManager.default
        let candidate = "/Applications/\(canonical)"
        let foundPath = fm.fileExists(atPath: candidate) ? candidate : nil
        let display = canonical.replacingOccurrences(of: ".app", with: "")

        entries.append(AppEntry(
            id: key,
            bundleName: canonical,
            displayName: display,
            appPath: foundPath,
            isSystemProtected: false,
            isArchived: false,
            isUploadingToICloud: false,
            needsApproval: false,
            isEligible: true,
            sizeBytes: 0,
            isRunning: false
        ))
        entries.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        writeEligibleList()
        setBanner(.success, title: "Added \(display) to eligible apps.")
    }

    func pickAppFromDisk() {
        let panel = NSOpenPanel()
        panel.title = "Choose applications eligible to offload"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        if panel.runModal() == .OK {
            for url in panel.urls {
                addByName(url.lastPathComponent)
            }
        }
    }

    func revealInFinder(_ entry: AppEntry) {
        guard let path = entry.appPath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    // MARK: - Single App Offload / Restore

    func runSingleAction(action: String, entry: AppEntry) {
        guard !isBusy else { return }
        if action == "archive" && entry.isSystemProtected { return }

        if action == "archive", let path = entry.appPath, let runningApp = findRunningApp(at: path) {
            let alert = NSAlert()
            alert.messageText = "\(entry.displayName) is currently running"
            alert.informativeText = "Quit \(entry.displayName) before offloading it to iCloud Drive."
            alert.alertStyle = .informational
            alert.addButton(withTitle: "Quit & Offload")
            alert.addButton(withTitle: "Cancel")

            if alert.runModal() != .alertFirstButtonReturn {
                setBanner(.info, title: "Cancelled — \(entry.displayName) is still running.")
                return
            }

            runningApp.terminate()
            let deadline = Date().addingTimeInterval(3.0)
            while !runningApp.isTerminated && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            if !runningApp.isTerminated {
                let failAlert = NSAlert()
                failAlert.messageText = "Could not quit \(entry.displayName)"
                failAlert.informativeText = "Please quit the app manually (⌘Q) and try offloading again."
                failAlert.alertStyle = .warning
                failAlert.addButton(withTitle: "OK")
                failAlert.runModal()
                return
            }
        }

        busyAppId = entry.id
        progressCurrent = 0
        progressTotal = 0
        progressText = action == "archive"
            ? "Offloading \(entry.displayName) to iCloud Drive…"
            : "Restoring \(entry.displayName) from iCloud Drive…"
        clearBanner()

        let script = engineScriptPath
        let bundle = entry.bundleName
        let displayName = entry.displayName

        Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [script, action, bundle]

            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe

            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let out = String(data: data, encoding: .utf8) ?? ""
                let lines = out.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let exitCode = proc.terminationStatus

                await MainActor.run {
                    self.busyAppId = nil
                    self.progressText = ""
                    self.reload()
                    if exitCode == 0 {
                        let title = action == "archive"
                            ? "\(displayName) offloaded to iCloud Drive."
                            : "\(displayName) restored to /Applications."
                        self.setBanner(.success, title: title, details: lines)
                    } else {
                        let reason = lines.last ?? "Process exited with code \(exitCode)."
                        self.setBanner(.error, title: "Could not \(action == "archive" ? "offload" : "restore") \(displayName): \(reason)", details: lines)
                    }
                }
            } catch {
                await MainActor.run {
                    self.busyAppId = nil
                    self.progressText = ""
                    self.setBanner(.error, title: "Engine error: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Batch Offload (All Eligible or Specific Selection)

    func runOffloadNow() {
        reload()
        let eligible = entries.filter { $0.isEligible && !$0.isArchived && !$0.isSystemProtected && $0.appPath != nil }
        runOffloadBatch(eligible)
    }

    func runOffloadSelected() {
        let targets = selectedEntries.filter { !$0.isArchived && !$0.isSystemProtected && $0.appPath != nil }
        guard !targets.isEmpty else { return }
        runOffloadBatch(targets)
    }

    func runRestoreSelected() {
        let targets = selectedEntries.filter { $0.isArchived && $0.appPath != nil }
        guard let first = targets.first else { return }
        runSingleAction(action: "restore", entry: first)
    }

    func runOffloadBatch(_ candidates: [AppEntry]) {
        guard !isBusy else { return }
        guard !candidates.isEmpty else {
            setBanner(.info, title: "No eligible apps to offload.")
            return
        }

        let openApps = candidates.filter { $0.isRunning }
        let closedApps = candidates.filter { !$0.isRunning }
        var queue = closedApps

        if !openApps.isEmpty {
            let namesList = openApps.map { "• \($0.displayName)" }.joined(separator: "\n")
            let alert = NSAlert()
            alert.messageText = "Running Apps Detected"
            alert.informativeText = "The following apps are currently open and must be quit before offloading:\n\n\(namesList)"
            alert.alertStyle = .informational

            if !closedApps.isEmpty {
                alert.addButton(withTitle: "Skip Running & Offload \(closedApps.count)")
                alert.addButton(withTitle: "Quit All & Offload \(candidates.count)")
                alert.addButton(withTitle: "Cancel")
                let resp = alert.runModal()
                if resp == .alertThirdButtonReturn {
                    setBanner(.info, title: "Offload cancelled.")
                    return
                } else if resp == .alertSecondButtonReturn {
                    quitApps(openApps)
                    queue = candidates
                }
            } else {
                alert.addButton(withTitle: "Quit & Offload (\(openApps.count))")
                alert.addButton(withTitle: "Cancel")
                if alert.runModal() != .alertFirstButtonReturn {
                    setBanner(.info, title: "Cancelled — quit running apps first.")
                    return
                }
                quitApps(openApps)
                queue = openApps
            }
        }

        let bundleNames = queue.map { $0.bundleName }
        guard !bundleNames.isEmpty else { return }

        isBatchRunning = true
        progressCurrent = 0
        progressTotal = bundleNames.count
        progressText = "Preparing to offload \(bundleNames.count) app\(bundleNames.count == 1 ? "" : "s")…"
        clearBanner()

        let script = engineScriptPath
        let args = [script, "archive-batch"] + bundleNames
        let expectedTotal = bundleNames.count

        Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = args
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe

            let buffer = SyncLineBuffer()
            let regex = try? NSRegularExpression(pattern: #"^\[(\d+)/(\d+)\]\s*(.+)$"#)

            let handle = pipe.fileHandleForReading
            handle.readabilityHandler = { fh in
                let chunk = fh.availableData
                guard !chunk.isEmpty, let text = String(data: chunk, encoding: .utf8) else { return }
                let newLines = text.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard !newLines.isEmpty else { return }

                buffer.append(newLines)

                var parsedCur: Int? = nil
                var parsedTot: Int? = nil
                var latestMsg = newLines.last ?? ""

                for line in newLines {
                    if let re = regex,
                       let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                       let r1 = Range(m.range(at: 1), in: line),
                       let r2 = Range(m.range(at: 2), in: line),
                       let r3 = Range(m.range(at: 3), in: line),
                       let c = Int(line[r1]), let t = Int(line[r2]) {
                        parsedCur = c
                        parsedTot = t
                        latestMsg = String(line[r3])
                    }
                }

                let curSnapshot = parsedCur
                let totSnapshot = parsedTot
                let msgSnapshot = latestMsg
                Task { @MainActor in
                    if let c = curSnapshot, let t = totSnapshot {
                        self.progressCurrent = c
                        self.progressTotal = t
                    }
                    self.progressText = msgSnapshot
                }
            }

            do {
                try proc.run()
                proc.waitUntilExit()
                handle.readabilityHandler = nil

                let tailData = handle.readDataToEndOfFile()
                if !tailData.isEmpty, let tailText = String(data: tailData, encoding: .utf8) {
                    let tailLines = tailText.components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    buffer.append(tailLines)
                }

                let exitCode = proc.terminationStatus
                let finalLines = buffer.snapshot()

                await MainActor.run {
                    self.isBatchRunning = false
                    self.progressCurrent = expectedTotal
                    self.progressText = ""
                    self.reload()

                    let summaryLine = finalLines.reversed().first(where: { $0.hasPrefix("Batch complete:") })
                    let hasWarnings = finalLines.contains(where: {
                        $0.contains("WARNING:") || $0.contains("Skipped") || $0.contains("Not archived:") || $0.contains("Failed")
                    })

                    if exitCode != 0 {
                        let errMsg = finalLines.last ?? "Offload queue failed (exit code \(exitCode))."
                        self.setBanner(.error, title: errMsg, details: finalLines)
                    } else if let summary = summaryLine {
                        let friendly = summary.replacingOccurrences(of: "archived", with: "offloaded")
                        self.setBanner(hasWarnings ? .warning : .success, title: friendly, details: finalLines)
                    } else {
                        self.setBanner(.success, title: "Offload queue finished.", details: finalLines)
                    }
                }
            } catch {
                handle.readabilityHandler = nil
                await MainActor.run {
                    self.isBatchRunning = false
                    self.progressText = ""
                    self.setBanner(.error, title: "Batch error: \(error.localizedDescription)")
                }
            }
        }
    }

    private func quitApps(_ apps: [AppEntry]) {
        for entry in apps {
            if let p = entry.appPath, let ra = findRunningApp(at: p) {
                ra.terminate()
            }
        }
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            let stillOpen = apps.contains { entry in
                guard let p = entry.appPath else { return false }
                return findRunningApp(at: p) != nil
            }
            if !stillOpen { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }
}

// MARK: - Reusable Accessible Components (Fase 3 — High Contrast >= 4.5:1)

struct StatusPill: View {
    let label: String
    let dotColor: Color
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: compact ? 6 : 7, height: compact ? 6 : 7)
                .accessibilityHidden(true)
            Text(label)
                .font(compact ? .caption2.weight(.medium) : .caption.weight(.medium))
                .foregroundColor(.primary)
        }
        .padding(.horizontal, compact ? 6 : 9)
        .padding(.vertical, compact ? 2 : 3)
        .background(Capsule().fill(dotColor.opacity(0.15)))
        .accessibilityElement(children: .combine)
    }
}

struct AppIconView: View {
    let path: String?
    let isArchived: Bool

    private var hasBakedCloudMask: Bool {
        guard let path = path else { return false }
        let marker = (path as NSString).appendingPathComponent("Contents/Resources/.oua-masked-v1")
        return FileManager.default.fileExists(atPath: marker)
    }

    var body: some View {
        let baked = isArchived && hasBakedCloudMask
        ZStack(alignment: .bottomTrailing) {
            if let path = path {
                Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 32, height: 32)
                    .opacity((isArchived && !baked) ? 0.55 : 1.0)
            } else {
                Image(systemName: "app.dashed")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 24, height: 24)
                    .foregroundColor(.secondary)
                    .frame(width: 32, height: 32)
            }

            if isArchived && !baked {
                Image(systemName: "icloud.and.arrow.down.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white)
                    .padding(2)
                    .background(Circle().fill(Color.accentColor))
                    .offset(x: 3, y: 3)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Main Content View

struct ContentView: View {
    @ObservedObject var store: ArchiverStore

    var body: some View {
        VStack(spacing: 0) {
            // 1. iCloud Drive Disabled Warning with Direct System Settings Button
            if !store.isICloudAvailable {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.icloud.fill")
                        .foregroundColor(.orange)
                        .accessibilityHidden(true)
                    Text("iCloud Drive is turned off. Enable it to offload and restore apps.")
                        .font(.callout)
                    Spacer()
                    Button("Open iCloud Settings") {
                        store.openICloudSettings()
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.orange.opacity(0.14))
                Divider()
            }

            // 2. Hero Storage Metric + Primary Action + Clickable Auto-Offload Summary
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("OUA")
                            .font(.custom("Avenir Next Heavy Italic", size: 22))
                            .tracking(0.6)
                            .foregroundColor(.secondary)
                            .accessibilityHidden(true)

                        Text(heroFreedText)
                            .font(.title2.weight(.bold))
                            .foregroundColor(.primary)

                        if store.potentialOffloadBytes > 0 {
                            Text("+ \(store.formatBytes(store.potentialOffloadBytes)) available")
                                .font(.callout.weight(.medium))
                                .foregroundColor(.secondary)
                        }
                    }

                    HStack(spacing: 10) {
                        Text(heroSubtitle)
                            .font(.caption)
                            .foregroundColor(.secondary)

                        Button {
                            store.onOpenSettings?()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: store.autoScheduleEnabled ? "clock.badge.checkmark" : "clock")
                                    .font(.caption2)
                                Text(store.autoOffloadSummary)
                                    .font(.caption.weight(.medium))
                            }
                            .foregroundColor(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(store.autoOffloadSummary). Open Settings to change.")
                        .help("Click to open OUA Settings (⌘,)")
                    }
                }

                Spacer()

                Button {
                    store.runOffloadNow()
                } label: {
                    Label("Offload Now (\(store.eligibleLocalCount))", systemImage: "icloud.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(store.isBusy || store.eligibleLocalCount == 0 || !store.isICloudAvailable)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            // 3. Top Operation Progress / Result Banner (Fase 4 — never hidden in footer!)
            if store.isBusy {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        if store.progressTotal > 0 {
                            ProgressView(value: Double(store.progressCurrent), total: Double(store.progressTotal))
                                .progressViewStyle(.linear)
                                .frame(maxWidth: 220)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(store.progressText.isEmpty ? "Working…" : store.progressText)
                            .font(.callout)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer()
                        if store.progressTotal > 0 {
                            Text("\(store.progressCurrent) of \(store.progressTotal)")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(Color.accentColor.opacity(0.08))
                Divider()
            } else if let kind = store.bannerKind, !store.bannerTitle.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: bannerIcon(kind))
                        .foregroundColor(bannerColor(kind))
                        .accessibilityHidden(true)
                    Text(store.bannerTitle)
                        .font(.callout)
                        .foregroundColor(.primary)
                        .lineLimit(2)
                    Spacer()
                    if !store.bannerDetails.isEmpty {
                        Button("Show Details") {
                            store.showingDetailsSheet = true
                        }
                        .controlSize(.small)
                    }
                    Button {
                        store.clearBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss message")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(bannerColor(kind).opacity(0.11))
                Divider()
            }

            // 4. Filter & Sort Bar (clean, fully labeled for VoiceOver)
            HStack(spacing: 12) {
                Picker("Filter applications", selection: $store.filterMode) {
                    ForEach(FilterMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 360)

                Spacer()

                HStack(spacing: 6) {
                    Text("Sort:")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Picker("Sort applications", selection: $store.sortMode) {
                        ForEach(SortMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 140)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.5))

            Divider()

            // 5. Application List with Multi-Selection & Context Menu
            if store.filteredEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary)
                    Text("No applications found in this view.")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $store.selectedAppIds) {
                    ForEach(store.filteredEntries) { entry in
                        AppRowView(entry: entry, store: store)
                            .tag(entry.id)
                            .contextMenu {
                                rowContextMenu(for: entry)
                            }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
        .frame(minWidth: 760, minHeight: 520)
        .searchable(text: $store.searchText, placement: .toolbar, prompt: "Search apps")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    store.pickAppFromDisk()
                } label: {
                    Label("Add App", systemImage: "plus")
                }
                .help("Choose an app from /Applications to allow offloading (⌘N)")

                Button {
                    store.reload()
                } label: {
                    Label("Reload", systemImage: "arrow.clockwise")
                }
                .help("Refresh app list and iCloud status (⌘R)")

                Button {
                    store.onOpenSettings?()
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Open OUA Settings (⌘,)")
            }
        }
        .sheet(isPresented: $store.showingDetailsSheet) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Operation Details")
                        .font(.headline)
                    Spacer()
                    Button("Done") {
                        store.showingDetailsSheet = false
                    }
                    .keyboardShortcut(.defaultAction)
                }
                Text(store.bannerTitle)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(store.bannerDetails.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(10)
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(NSColor.textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.2), lineWidth: 1))
            }
            .padding(18)
            .frame(width: 520, height: 340)
        }
    }

    private var heroFreedText: String {
        if store.freedBytes > 0 {
            return "\(store.formatBytes(store.freedBytes)) freed"
        }
        return "0 MB freed"
    }

    private var heroSubtitle: String {
        var parts: [String] = []
        if store.archivedCount > 0 {
            parts.append("\(store.archivedCount) in iCloud")
        }
        if store.uploadingCount > 0 {
            parts.append("\(store.uploadingCount) uploading to iCloud")
        }
        if store.eligibleLocalCount > 0 {
            parts.append("\(store.eligibleLocalCount) eligible")
        }
        if parts.isEmpty {
            return "System apps stay locked. Toggle apps below to allow offloading."
        }
        return parts.joined(separator: " · ")
    }

    private func bannerIcon(_ kind: BannerKind) -> String {
        switch kind {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private func bannerColor(_ kind: BannerKind) -> Color {
        switch kind {
        case .info: return .blue
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    @ViewBuilder
    private func rowContextMenu(for entry: AppEntry) -> some View {
        let targets: [AppEntry] = store.selectedAppIds.contains(entry.id) && store.selectedEntries.count > 1
            ? store.selectedEntries
            : [entry]

        let offloadable = targets.filter { !$0.isSystemProtected && !$0.isArchived && $0.appPath != nil }
        let restorable = targets.filter { $0.isArchived && $0.appPath != nil }

        if !offloadable.isEmpty {
            Button(offloadable.count == 1 ? "Offload \(offloadable[0].displayName)" : "Offload \(offloadable.count) Apps") {
                if offloadable.count == 1 {
                    store.runSingleAction(action: "archive", entry: offloadable[0])
                } else {
                    store.runOffloadBatch(offloadable)
                }
            }
            .disabled(store.isBusy || !store.isICloudAvailable)
        }

        if restorable.count == 1 {
            Button("Restore \(restorable[0].displayName)") {
                store.runSingleAction(action: "restore", entry: restorable[0])
            }
            .disabled(store.isBusy)
        }

        if !entry.isSystemProtected && !entry.isArchived {
            Divider()
            if entry.isEligible {
                Button("Keep on Mac") {
                    if targets.count > 1 {
                        store.setEligibleForSelection(false)
                    } else {
                        store.setEligible(entry, false)
                    }
                }
            } else {
                Button("Allow Offloading") {
                    if targets.count > 1 {
                        store.setEligibleForSelection(true)
                    } else {
                        store.setEligible(entry, true)
                    }
                }
            }
        }

        if entry.appPath != nil {
            Divider()
            Button("Reveal in Finder") {
                store.revealInFinder(entry)
            }
        }
    }
}

// MARK: - App Row View

struct AppRowView: View {
    let entry: AppEntry
    @ObservedObject var store: ArchiverStore

    var body: some View {
        HStack(spacing: 12) {
            AppIconView(path: entry.appPath, isArchived: entry.isArchived)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.displayName)
                        .font(.body.weight(.medium))

                    if entry.isRunning && entry.isEligible && !entry.isArchived {
                        StatusPill(label: "Running", dotColor: .red, compact: true)
                    }
                    if entry.needsApproval && !entry.isArchived {
                        StatusPill(label: "Needs approval", dotColor: .orange, compact: true)
                    }
                }
            }

            Spacer()

            let sizeText = store.formatBytes(entry.sizeBytes)
            if !sizeText.isEmpty {
                Text(sizeText)
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                    .frame(width: 68, alignment: .trailing)
            }

            // High-contrast Status Pill (>= 4.5:1 via .primary text + colored indicator dot)
            if entry.isArchived {
                if entry.isUploadingToICloud {
                    StatusPill(label: "Uploading to iCloud", dotColor: .orange)
                } else {
                    StatusPill(label: "In iCloud", dotColor: .blue)
                }
            } else if entry.isSystemProtected {
                StatusPill(label: "System", dotColor: .gray)
            } else if entry.isEligible {
                StatusPill(label: "Eligible", dotColor: .orange)
            } else {
                StatusPill(label: "Keep on Mac", dotColor: .green)
            }

            // Action button for /Applications user apps
            if !entry.isSystemProtected && entry.appPath != nil {
                if store.busyAppId == entry.id {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 78)
                        .accessibilityLabel("Processing \(entry.displayName)")
                } else if entry.isArchived {
                    Button("Restore") {
                        store.runSingleAction(action: "restore", entry: entry)
                    }
                    .controlSize(.small)
                    .frame(width: 78)
                    .disabled(store.isBusy)
                    .accessibilityLabel("Restore \(entry.displayName) from iCloud")
                } else if entry.isEligible {
                    Button("Offload") {
                        store.runSingleAction(action: "archive", entry: entry)
                    }
                    .controlSize(.small)
                    .frame(width: 78)
                    .disabled(store.isBusy || !store.isICloudAvailable)
                    .accessibilityLabel("Offload \(entry.displayName) to iCloud")
                } else {
                    Spacer().frame(width: 78)
                }
            } else {
                Spacer().frame(width: 78)
            }

            // Opt-in eligibility toggle (or lock icon for System apps)
            if entry.isSystemProtected {
                Image(systemName: "lock.fill")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .frame(width: 40, alignment: .center)
                    .accessibilityLabel("\(entry.displayName) is a protected System app")
                    .help("System apps are always kept on your Mac")
            } else {
                Toggle("Allow offloading \(entry.displayName)", isOn: Binding(
                    get: { entry.isEligible },
                    set: { newVal in store.setEligible(entry, newVal) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .disabled(entry.isArchived || store.isBusy)
                .help(entry.isEligible ? "Switch off to keep on Mac" : "Switch on to allow offloading")
            }
        }
        .padding(.vertical, 3)
    }
}

// MARK: - Native Settings Window (⌘,)

struct SettingsView: View {
    @ObservedObject var store: ArchiverStore

    var body: some View {
        Form {
            Section("Automatic Offloading") {
                Toggle("Enable Auto-Offload", isOn: Binding(
                    get: { store.autoScheduleEnabled },
                    set: { newVal in store.setAutoSchedule(newVal) }
                ))
                .controlSize(.small)

                Picker("Offload after inactivity", selection: Binding(
                    get: { store.autoOffloadDays },
                    set: { newVal in store.setAutoOffloadDays(newVal) }
                )) {
                    ForEach(ArchiverStore.allowedDays, id: \.self) { days in
                        Text(store.dayLabel(days)).tag(days)
                    }
                }
                .pickerStyle(.menu)

                Text("Checks silently at startup (+60 s delay) and every hour in low-priority background mode, and evicts finished iCloud uploads to free SSD space.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Finder Integration") {
                Toggle("Install \"Offload with OUA\" Quick Action", isOn: Binding(
                    get: { store.finderQuickActionEnabled },
                    set: { newVal in store.setFinderQuickAction(newVal) }
                ))
                .controlSize(.small)

                Text("After enabling, right-click any app in /Applications → Quick Actions → Customize… and check \"Offload with OUA\" once.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("iCloud Storage") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Free Local iCloud Copies")
                            .font(.body)
                        Text("Requests macOS to evict already-uploaded app archives from your internal SSD.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("Evict Now") {
                        store.triggerSilentEvict(showBanner: true)
                    }
                    .controlSize(.small)
                    .disabled(!store.isICloudAvailable)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 470, height: 350)
    }
}

// MARK: - App Delegate & Complete macOS Menu Bar

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var settingsWindow: NSWindow?
    let store = ArchiverStore()

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

        store.onOpenSettings = { [weak self] in
            self?.openSettings()
        }

        let contentView = ContentView(store: store)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 610),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.delegate = self
        window.title = "OUA"
        window.subtitle = "Offload Unused Apps"
        window.toolbarStyle = .unified
        window.center()
        window.setFrameAutosaveName("main")
        window.contentView = NSHostingView(rootView: contentView)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === window && store.isBusy {
            return confirmAbortBusyOperation()
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if store.isBusy {
            return confirmAbortBusyOperation() ? .terminateNow : .terminateCancel
        }
        return .terminateNow
    }

    private func confirmAbortBusyOperation() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Operation in Progress"
        alert.informativeText = "OUA is currently offloading or restoring apps. Quitting now may interrupt the operation."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Keep Running")
        alert.addButton(withTitle: "Quit Anyway")
        return alert.runModal() == .alertSecondButtonReturn
    }

    @objc func openSettings() {
        if let existing = settingsWindow {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let sw = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 350),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        sw.title = "OUA Settings"
        sw.isReleasedWhenClosed = false
        sw.center()
        sw.contentView = NSHostingView(rootView: SettingsView(store: store))
        self.settingsWindow = sw
        sw.makeKeyAndOrderFront(nil)
    }

    @objc func showAboutPanel() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.3.1"
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "OUA — Offload Unused Apps",
            .applicationVersion: version,
            .credits: NSAttributedString(
                string: "Free & MIT Open Source for Apple Silicon (macOS 14+)\nhttps://github.com/fonsecajr/oua",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            )
        ])
    }

    @objc func menuAddApp() {
        store.pickAppFromDisk()
    }

    @objc func menuReload() {
        store.reload()
    }

    @objc func menuOffloadAll() {
        store.runOffloadNow()
    }

    @objc func menuOffloadSelected() {
        store.runOffloadSelected()
    }

    @objc func menuRestoreSelected() {
        store.runRestoreSelected()
    }

    @objc func menuFocusSearch() {
        // Trigger standard macOS toolbar search field focus
        if let toolbar = window.toolbar {
            for item in toolbar.items {
                if let searchItem = item as? NSSearchToolbarItem {
                    searchItem.beginSearchInteraction()
                    return
                }
            }
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About OUA", action: #selector(showAboutPanel), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide OUA", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit OUA", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit Menu
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Find…", action: #selector(menuFocusSearch), keyEquivalent: "f")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Apps Menu (App-Specific Commands)
        let appsMenuItem = NSMenuItem()
        let appsMenu = NSMenu(title: "Apps")
        appsMenu.addItem(withTitle: "Add App…", action: #selector(menuAddApp), keyEquivalent: "n")
        appsMenu.addItem(withTitle: "Reload List", action: #selector(menuReload), keyEquivalent: "r")
        appsMenu.addItem(.separator())
        let offloadAll = appsMenu.addItem(withTitle: "Offload All Eligible…", action: #selector(menuOffloadAll), keyEquivalent: "O")
        offloadAll.keyEquivalentModifierMask = [.command, .shift]
        appsMenu.addItem(withTitle: "Offload Selected", action: #selector(menuOffloadSelected), keyEquivalent: "o")
        appsMenu.addItem(withTitle: "Restore Selected", action: #selector(menuRestoreSelected), keyEquivalent: "d")
        appsMenuItem.submenu = appsMenu
        mainMenu.addItem(appsMenuItem)

        // Window Menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
