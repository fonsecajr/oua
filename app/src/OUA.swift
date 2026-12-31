import Cocoa
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Model

struct AppEntry: Identifiable, Hashable {
    let id: String              // normalized lowercase bundle filename (e.g. "affinity.app")
    let bundleName: String      // actual filename (e.g. "Affinity.app")
    let displayName: String     // display name (e.g. "Affinity")
    let appPath: String?        // path on disk if installed
    let isSystemProtected: Bool // macOS system apps + Safari + OUA (always protected)
    let isArchived: Bool        // placeholder stub in /Applications
    var isEligible: Bool        // opt-in: user selected this app as eligible for archiving
    var sizeBytes: Int64        // physical size on disk (or archived size from registry)
    var isRunning: Bool         // currently open in macOS
}

enum FilterMode: String, CaseIterable, Identifiable {
    case all = "All"
    case eligible = "Eligible"
    case archived = "In iCloud"
    case protected = "Protected"

    var id: String { rawValue }
}

enum SortMode: String, CaseIterable, Identifiable {
    case name = "Name"
    case size = "Largest"

    var id: String { rawValue }
}

// MARK: - Store

@MainActor
final class ArchiverStore: ObservableObject {
    @Published var entries: [AppEntry] = []
    @Published var searchText: String = ""
    @Published var filterMode: FilterMode = .all
    @Published var sortMode: SortMode = .name
    @Published var autoOffloadDays: Int = 90
    @Published var autoScheduleEnabled: Bool = false
    @Published var finderQuickActionEnabled: Bool = false
    @Published var isICloudAvailable: Bool = true
    @Published var statusMessage: String = ""
    @Published var busyAppId: String? = nil
    @Published var isBatchRunning: Bool = false
    @Published var showingAddSheet: Bool = false
    @Published var manualName: String = ""

    static let allowedDays: [Int] = [1, 7, 30, 90]

    let stateDir: URL
    let eligibleListURL: URL
    let settingsURL: URL
    let registryURL: URL
    let launchAgentURL: URL
    let quickActionURL: URL
    let engineScriptPath: String
    private var preservedCustomSettings: [String: String] = [:]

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
            case .archived:
                if !item.isArchived { return false }
            case .protected:
                if item.isEligible || item.isArchived { return false }
            }
            if q.isEmpty { return true }
            return item.displayName.lowercased().contains(q) || item.bundleName.lowercased().contains(q)
        }
        switch sortMode {
        case .name:
            return filtered.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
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

    var protectedCount: Int {
        entries.filter { !$0.isEligible && !$0.isArchived }.count
    }

    func loadSettings() {
        guard let content = try? String(contentsOf: settingsURL, encoding: .utf8) else { return }
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let k = String(parts[0]).trimmingCharacters(in: .whitespaces)
            let v = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if k == "AUTO_OFFLOAD_DAYS", let val = Int(v), Self.allowedDays.contains(val) {
                self.autoOffloadDays = val
            } else {
                preservedCustomSettings[k] = v
            }
        }
    }

    func setAutoOffloadDays(_ days: Int) {
        self.autoOffloadDays = days
        let fm = FileManager.default
        try? fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
        var lines = ["AUTO_OFFLOAD_DAYS=\(days)"]
        for (k, v) in preservedCustomSettings.sorted(by: { $0.key < $1.key }) {
            lines.append("\(k)=\(v)")
        }
        let text = lines.joined(separator: "\n") + "\n"
        do {
            try text.write(to: settingsURL, atomically: true, encoding: .utf8)
            statusMessage = "Auto-archive set to \(days) \(days == 1 ? "day" : "days") of inactivity."
        } catch {
            statusMessage = "Failed to save setting: \(error.localizedDescription)"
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
                statusMessage = "Auto-offload enabled (checks at startup and every hour)."
            } catch {
                autoScheduleEnabled = false
                statusMessage = "Failed to enable auto-offload schedule: \(error.localizedDescription)"
            }
        } else {
            runLaunchctl(["bootout", "gui/\(uid)", plistPath])
            try? fm.removeItem(at: launchAgentURL)
            autoScheduleEnabled = false
            statusMessage = "Auto-offload disabled."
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
  <string>1.2.0</string>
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
                statusMessage = "Installed! Right-click an app in Finder → Quick Actions → Customize… → enable Offload with OUA."
            } catch {
                finderQuickActionEnabled = false
                statusMessage = "Failed to install Finder Quick Action: \(error.localizedDescription)"
            }
        } else {
            try? fm.removeItem(at: quickActionURL)
            refreshFinderServices()
            finderQuickActionEnabled = false
            statusMessage = "Finder Quick Action removed."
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

    private func isSystemApp(name: String, path: String?) -> Bool {
        if let p = path, p.hasPrefix("/System/") || p.hasPrefix("/Applications/Utilities/") {
            return true
        }
        return Self.alwaysProtectedNames.contains(name.lowercased())
    }

    private func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        let withExt = (lower.hasSuffix(".app") || lower.hasSuffix(".bundle")) ? trimmed : "\(trimmed).app"
        return withExt.lowercased()
    }

    private func canonicalBundleName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasSuffix(".app") || lower.hasSuffix(".bundle") {
            return trimmed
        }
        return "\(trimmed).app"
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
            statusMessage = "Failed to save list: \(error.localizedDescription)"
        }
    }

    private func readArchivedSizesMB() -> [String: Int64] {
        var map: [String: Int64] = [:]
        guard let content = try? String(contentsOf: registryURL, encoding: .utf8) else { return map }
        for line in content.components(separatedBy: .newlines) {
            let cols = line.components(separatedBy: "\t")
            if cols.count >= 4, let mb = Int64(cols[3]) {
                map[cols[0].lowercased()] = mb * 1024 * 1024
            }
        }
        return map
    }

    func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        let gb = Double(bytes) / 1_073_741_824.0
        if gb >= 1.0 {
            return String(format: "%.1f GB", gb)
        }
        let mb = Double(bytes) / 1_048_576.0
        if mb >= 1.0 {
            return String(format: "%.0f MB", mb)
        }
        return "< 1 MB"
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
        let archivedSizes = readArchivedSizesMB()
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

                byKey[key] = AppEntry(
                    id: key,
                    bundleName: name,
                    displayName: disp,
                    appPath: fullPath,
                    isSystemProtected: sysProtected,
                    isArchived: archived,
                    isEligible: !sysProtected && (archived || eligibleMap[key] != nil),
                    sizeBytes: archived ? (archivedSizes[key] ?? 0) : 0,
                    isRunning: running
                )
            }
        }

        // 2. Scan System & Utilities apps (always protected)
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
                        isEligible: false,
                        sizeBytes: 0,
                        isRunning: false
                    )
                }
            }
        }

        // 3. Any remaining manual eligible entries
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
                isEligible: true,
                sizeBytes: 0,
                isRunning: false
            )
        }

        self.entries = byKey.values.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
        loadSizesAsync()
    }

    func setEligible(_ entry: AppEntry, _ enabled: Bool) {
        guard !entry.isSystemProtected else { return }
        guard let idx = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[idx].isEligible = enabled
        if !enabled && entries[idx].appPath == nil {
            let removedName = entries[idx].displayName
            entries.remove(at: idx)
            writeEligibleList()
            statusMessage = "Removed from eligible list: \(removedName)"
            return
        }
        writeEligibleList()
        statusMessage = enabled
            ? "Marked as eligible for archiving: \(entry.displayName)"
            : "Protected from archiving: \(entry.displayName)"
    }

    func addByName(_ rawName: String) {
        let canonical = canonicalBundleName(rawName)
        let key = normalize(canonical)
        guard !key.isEmpty else { return }

        if isSystemApp(name: canonical, path: nil) {
            let alert = NSAlert()
            alert.messageText = "System App Protected"
            alert.informativeText = "\(canonical) is a protected macOS System app and cannot be added as archivable."
            alert.alertStyle = .informational
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }

        if let idx = entries.firstIndex(where: { $0.id == key }) {
            if entries[idx].isSystemProtected {
                statusMessage = "\(entries[idx].displayName) is a protected System app."
                return
            }
            entries[idx].isEligible = true
            writeEligibleList()
            statusMessage = "Marked as eligible for archiving: \(entries[idx].displayName)"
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
            isEligible: true,
            sizeBytes: 0,
            isRunning: false
        ))
        entries.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        writeEligibleList()
        statusMessage = "Added as eligible for archiving: \(display)"
    }

    func pickAppFromDisk() {
        let panel = NSOpenPanel()
        panel.title = "Choose application to mark as eligible for archiving"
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

    func revealListInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([eligibleListURL])
    }

    func runArchiver(action: String, entry: AppEntry) {
        guard busyAppId == nil && !isBatchRunning else { return }
        if action == "archive" && entry.isSystemProtected { return }

        if action == "archive", let path = entry.appPath, let runningApp = findRunningApp(at: path) {
            let alert = NSAlert()
            alert.messageText = "\(entry.displayName) is currently running"
            alert.informativeText = "Please quit \(entry.displayName) before offloading it to iCloud Drive."
            alert.alertStyle = .informational
            alert.addButton(withTitle: "Quit & Archive")
            alert.addButton(withTitle: "Cancel")

            let resp = alert.runModal()
            if resp != .alertFirstButtonReturn {
                statusMessage = "Cancelled (\(entry.displayName) is still running)."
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
                failAlert.informativeText = "Please quit the app manually (⌘Q) and try archiving again."
                failAlert.alertStyle = .warning
                failAlert.addButton(withTitle: "OK")
                failAlert.runModal()
                return
            }
        }

        busyAppId = entry.id
        statusMessage = action == "archive"
            ? "Archiving \(entry.displayName) to iCloud Drive..."
            : "Restoring \(entry.displayName) from iCloud Drive..."

        let script = engineScriptPath
        let bundle = entry.bundleName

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
                let exitCode = proc.terminationStatus

                await MainActor.run {
                    self.busyAppId = nil
                    self.reload()
                    if exitCode == 0 {
                        let lastLine = out.components(separatedBy: .newlines).reversed().first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
                        self.statusMessage = lastLine.isEmpty
                            ? (action == "archive" ? "\(entry.displayName) archived to iCloud Drive!" : "\(entry.displayName) restored!")
                            : lastLine
                    } else {
                        let lastLine = out.components(separatedBy: .newlines).reversed().first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? "Failed (exit code \(exitCode))"
                        self.statusMessage = "Error: \(lastLine)"
                    }
                }
            } catch {
                await MainActor.run {
                    self.busyAppId = nil
                    self.statusMessage = "Engine error: \(error.localizedDescription)"
                }
            }
        }
    }

    func runArchiveNow() {
        guard busyAppId == nil && !isBatchRunning else { return }

        reload()
        let archivables = entries.filter { $0.isEligible && !$0.isArchived && !$0.isSystemProtected && $0.appPath != nil }
        guard !archivables.isEmpty else {
            statusMessage = "No eligible apps to archive."
            return
        }

        let openApps = archivables.filter { $0.isRunning }
        let closedApps = archivables.filter { !$0.isRunning }
        var queue = closedApps

        if !openApps.isEmpty {
            let namesList = openApps.map { "• \($0.displayName)" }.joined(separator: "\n")
            let alert = NSAlert()
            alert.messageText = "Running Apps Detected"
            alert.informativeText = "The following eligible apps are currently running and must be closed before archiving:\n\n\(namesList)"
            alert.alertStyle = .informational

            if !closedApps.isEmpty {
                alert.addButton(withTitle: "Skip Running & Archive \(closedApps.count)")
                alert.addButton(withTitle: "Quit All & Archive \(archivables.count)")
                alert.addButton(withTitle: "Cancel")
                let resp = alert.runModal()
                if resp == .alertThirdButtonReturn {
                    statusMessage = "Batch archive cancelled."
                    return
                } else if resp == .alertSecondButtonReturn {
                    for entry in openApps {
                        if let p = entry.appPath, let ra = findRunningApp(at: p) {
                            ra.terminate()
                        }
                    }
                    let deadline = Date().addingTimeInterval(3.0)
                    while Date() < deadline {
                        let stillOpen = openApps.contains { entry in
                            guard let p = entry.appPath else { return false }
                            return findRunningApp(at: p) != nil
                        }
                        if !stillOpen { break }
                        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                    }
                    queue = archivables
                }
            } else {
                alert.addButton(withTitle: "Quit & Archive (\(openApps.count))")
                alert.addButton(withTitle: "Cancel")
                let resp = alert.runModal()
                if resp != .alertFirstButtonReturn {
                    statusMessage = "Cancelled (please quit running apps first)."
                    return
                }
                for entry in openApps {
                    if let p = entry.appPath, let ra = findRunningApp(at: p) {
                        ra.terminate()
                    }
                }
                let deadline = Date().addingTimeInterval(3.0)
                while Date() < deadline {
                    let stillOpen = openApps.contains { entry in
                        guard let p = entry.appPath else { return false }
                        return findRunningApp(at: p) != nil
                    }
                    if !stillOpen { break }
                    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                }
                queue = openApps
            }
        }

        let bundleNames = queue.map { $0.bundleName }
        guard !bundleNames.isEmpty else { return }

        isBatchRunning = true
        statusMessage = "Starting archive queue for \(bundleNames.count) app(s)..."

        let script = engineScriptPath
        let args = [script, "archive-batch"] + bundleNames

        Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = args
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe

            let handle = pipe.fileHandleForReading
            handle.readabilityHandler = { fh in
                let chunk = fh.availableData
                guard !chunk.isEmpty, let text = String(data: chunk, encoding: .utf8) else { return }
                let lines = text.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if let latest = lines.last {
                    Task { @MainActor in
                        self.statusMessage = latest
                    }
                }
            }

            do {
                try proc.run()
                proc.waitUntilExit()
                handle.readabilityHandler = nil
                await MainActor.run {
                    self.isBatchRunning = false
                    self.reload()
                }
            } catch {
                handle.readabilityHandler = nil
                await MainActor.run {
                    self.isBatchRunning = false
                    self.statusMessage = "Batch error: \(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - Views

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
                    .frame(width: 30, height: 30)
                    .opacity((isArchived && !baked) ? 0.65 : 1.0)
            } else {
                Image(systemName: "app.dashed")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 24, height: 24)
                    .foregroundColor(.secondary)
                    .frame(width: 30, height: 30)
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
    }
}

struct ContentView: View {
    @ObservedObject var store: ArchiverStore

    var body: some View {
        VStack(spacing: 0) {
            if !store.isICloudAvailable {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.icloud.fill")
                        .foregroundColor(.orange)
                    Text("iCloud Drive is disabled. Enable iCloud Drive in System Settings → Apple Account → iCloud to offload apps.")
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.14))
                Divider()
            }

            // Header
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("OUA")
                                .font(.custom("Avenir Next Heavy Italic", size: 27))
                                .tracking(0.8)
                            Text("Offload Unused Apps")
                                .font(.custom("Avenir Next Medium Italic", size: 13))
                                .foregroundColor(.secondary)
                        }
                        Text("System apps are always protected. Toggle which apps are eligible to offload to iCloud Drive (\(store.autoOffloadDays)-day rule or Archive Now).")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 8) {
                        StatBadge(title: "Eligible", count: store.eligibleLocalCount, color: .orange)
                        StatBadge(title: "In iCloud", count: store.archivedCount, color: .blue)
                        StatBadge(title: "Protected", count: store.protectedCount, color: .green)
                    }
                }

                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)
                        TextField("Search applications...", text: $store.searchText)
                            .textFieldStyle(.plain)
                        if !store.searchText.isEmpty {
                            Button {
                                store.searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color(NSColor.controlBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.gray.opacity(0.25), lineWidth: 1))

                    Picker("", selection: $store.filterMode) {
                        ForEach(FilterMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 310)

                    Picker("", selection: $store.sortMode) {
                        ForEach(SortMode.allCases) { s in
                            Text(s.rawValue).tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 135)
                }

                // Quick batch action bar + Auto-Offload days selector + Daily Schedule toggle
                HStack(spacing: 12) {
                    Button {
                        store.runArchiveNow()
                    } label: {
                        Label("Archive Now (\(store.eligibleLocalCount))", systemImage: "icloud.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isBatchRunning || store.busyAppId != nil || store.eligibleLocalCount == 0 || !store.isICloudAvailable)

                    if store.isBatchRunning {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        Toggle(isOn: Binding(
                            get: { store.autoScheduleEnabled },
                            set: { newVal in store.setAutoSchedule(newVal) }
                        )) {
                            Text("Auto-Offload")
                                .font(.caption.weight(.medium))
                                .foregroundColor(.secondary)
                        }
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .help("Automatically checks at startup and every hour to offload eligible unused apps")

                        Divider().frame(height: 16)

                        Text("After:")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)
                        Picker("", selection: Binding(
                            get: { store.autoOffloadDays },
                            set: { newVal in store.setAutoOffloadDays(newVal) }
                        )) {
                            Text("1d").tag(1)
                            Text("7d").tag(7)
                            Text("30d").tag(30)
                            Text("90d").tag(90)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 180)
                    }
                }
            }
            .padding(14)
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            // List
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
                List {
                    ForEach(store.filteredEntries) { entry in
                        AppRowView(entry: entry, store: store)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }

            Divider()

            // Footer toolbar
            HStack(spacing: 10) {
                Button {
                    store.pickAppFromDisk()
                } label: {
                    Label("Add App...", systemImage: "plus.app")
                }

                Button {
                    store.manualName = ""
                    store.showingAddSheet = true
                } label: {
                    Label("Add by Name", systemImage: "text.badge.plus")
                }

                Divider().frame(height: 16)

                Toggle(isOn: Binding(
                    get: { store.finderQuickActionEnabled },
                    set: { newVal in store.setFinderQuickAction(newVal) }
                )) {
                    Text("Finder Quick Action")
                        .font(.caption.weight(.medium))
                        .foregroundColor(.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help("Installs 'Offload with OUA' Quick Action. Enable it once via Finder: Right-click app → Quick Actions → Customize…")

                Spacer()

                if !store.statusMessage.isEmpty {
                    Text(store.statusMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer()

                Button {
                    store.reload()
                    store.statusMessage = "List refreshed."
                } label: {
                    Label("Reload", systemImage: "arrow.clockwise")
                }

                Button {
                    store.revealListInFinder()
                } label: {
                    Label("Open List", systemImage: "doc.text")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(NSColor.windowBackgroundColor))
        }
        .frame(minWidth: 780, minHeight: 540)
        .sheet(isPresented: $store.showingAddSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Add Eligible App by Name")
                    .font(.headline)
                Text("Enter the app name (with or without .app). Example: Blender or CapCut.app")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField("Application name", text: $store.manualName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        if !store.manualName.trimmingCharacters(in: .whitespaces).isEmpty {
                            store.addByName(store.manualName)
                            store.showingAddSheet = false
                        }
                    }
                HStack {
                    Spacer()
                    Button("Cancel") {
                        store.showingAddSheet = false
                    }
                    .keyboardShortcut(.cancelAction)

                    Button("Add") {
                        store.addByName(store.manualName)
                        store.showingAddSheet = false
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.manualName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 400)
        }
    }
}

struct StatBadge: View {
    let title: String
    let count: Int
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text("\(title): \(count)")
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.12)))
    }
}

struct AppRowView: View {
    let entry: AppEntry
    @ObservedObject var store: ArchiverStore

    var body: some View {
        HStack(spacing: 12) {
            AppIconView(path: entry.appPath, isArchived: entry.isArchived)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.displayName)
                        .font(.body.weight(.medium))
                    if entry.isSystemProtected {
                        Text("System")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.gray.opacity(0.18)))
                            .foregroundColor(.secondary)
                    } else if entry.appPath == nil {
                        Text("Manual")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.purple.opacity(0.15)))
                            .foregroundColor(.purple)
                    }
                    if entry.isRunning && entry.isEligible && !entry.isArchived {
                        Text("Running")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.red.opacity(0.15)))
                            .foregroundColor(.red)
                    }
                }
            }

            Spacer()

            let sizeText = store.formatBytes(entry.sizeBytes)
            if !sizeText.isEmpty {
                Text(sizeText)
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                    .frame(width: 62, alignment: .trailing)
            }

            // Status pill
            if entry.isArchived {
                Text("In iCloud")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.blue)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.blue.opacity(0.12)))
            } else if entry.isEligible {
                Text("Eligible")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.orange.opacity(0.12)))
            } else {
                Text("Protected")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.green.opacity(0.12)))
            }

            // Action button for /Applications user apps
            if !entry.isSystemProtected && entry.appPath != nil {
                if store.busyAppId == entry.id {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 78)
                } else if entry.isArchived {
                    Button("Restore") {
                        store.runArchiver(action: "restore", entry: entry)
                    }
                    .controlSize(.small)
                    .frame(width: 78)
                } else if entry.isEligible {
                    Button("Archive") {
                        store.runArchiver(action: "archive", entry: entry)
                    }
                    .controlSize(.small)
                    .frame(width: 78)
                    .disabled(!store.isICloudAvailable)
                } else {
                    Spacer().frame(width: 78)
                }
            } else {
                Spacer().frame(width: 78)
            }

            // Opt-in eligibility switch (or lock icon for protected System apps)
            if entry.isSystemProtected {
                Image(systemName: "lock.fill")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .frame(width: 38, alignment: .center)
                    .help("System apps are always protected by default")
            } else {
                Toggle("", isOn: Binding(
                    get: { entry.isEligible },
                    set: { newVal in store.setEligible(entry, newVal) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .disabled(entry.isArchived)
                .help(entry.isEligible ? "Disable archiving (protect app)" : "Enable archiving for this app")
            }
        }
        .padding(.vertical, 3)
    }
}

// MARK: - App Delegate & Main

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    let store = ArchiverStore()

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

        let contentView = ContentView(store: store)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.center()
        window.title = "OUA — Offload Unused Apps"
        window.contentView = NSHostingView(rootView: contentView)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit OUA", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
