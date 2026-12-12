import Foundation
import AppKit
import CryptoKit
import Darwin

struct LoaderSettings: Codable, Equatable {
    var schema = 1
    var sourceApplication: String
    var dataMode: String
    var dataDirectory: String
    var scriptHTTPLocal: Bool?
    var scriptHTTPOnline: Bool?
    var hostDataNamespace: Bool?
    var isolateHostData: Bool { hostDataNamespace ?? false }
    static var supportsHostIsolation: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }
    var allowScriptHTTPLocal: Bool { scriptHTTPLocal ?? true }
    var allowScriptHTTPOnline: Bool { scriptHTTPOnline ?? true }
}
struct RuntimeReceipt: Codable {
    var fingerprint: String
    var sourceApplication: String
    var sourceVersion: String
    var appDirectory: String
    var createdAt: String
    var hostBundleIdentifier: String?
}
struct LoaderError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
let fm = FileManager.default
let defaults = UserDefaults.standard
let home = fm.homeDirectoryForCurrentUser
let originalData = home.appendingPathComponent("Library/Application Support/Dreamtonics/Synthesizer V Studio 2")
let alongsideData = originalData.deletingLastPathComponent().appendingPathComponent("Open SV2 Loader")
let arguments = Array(CommandLine.arguments.dropFirst())
let interactiveLaunch = arguments.isEmpty || arguments == ["--settings"]
func canonical(_ path: String) -> URL {
    URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
}
func child(_ item: URL, of directory: URL) -> Bool {
    item.path == directory.path || item.path.hasPrefix(directory.path + "/")
}
func run(_ executable: String, _ args: [String]) throws -> String {
    let process = Process(); let output = Pipe()
    process.executableURL = URL(fileURLWithPath: executable); process.arguments = args
    process.standardOutput = output; process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    guard process.terminationStatus == 0 else { throw LoaderError(message: "\(executable): \(text)") }
    return text
}
func writeJSON<T: Encodable>(_ value: T, to path: URL) throws {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(value).write(to: path, options: .atomic)
}
func currentSettings() throws -> LoaderSettings {
    let selected = defaults.string(forKey: "loaderDataDirectory") ?? alongsideData.path
    let path = canonical(selected).appendingPathComponent("settings.json")
    if fm.fileExists(atPath: path.path) { return try JSONDecoder().decode(LoaderSettings.self, from: Data(contentsOf: path)) }
    return LoaderSettings(sourceApplication: "/Applications/Synthesizer V Studio 2 Pro.app", dataMode: canonical(selected) == canonical(alongsideData.path) ? "alongside-original-data" : "independent", dataDirectory: selected, hostDataNamespace: LoaderSettings.supportsHostIsolation)
}
func validate(_ settings: LoaderSettings) throws {
    guard ["alongside-original-data", "independent"].contains(settings.dataMode) else { throw LoaderError(message: "Unknown data directory mode.") }
    let source = canonical(settings.sourceApplication); let root = canonical(settings.dataDirectory)
    guard !child(root, of: source), !child(root, of: originalData), root.path != home.path, root.path != "/" else {
        throw LoaderError(message: "Choose a separate Loader data folder. The official application and original data folder are preserved.")
    }
    guard fm.fileExists(atPath: source.appendingPathComponent("Contents/Info.plist").path) else { throw LoaderError(message: "The official SV2 application was not found.") }
}
func saveSettings(_ settings: LoaderSettings, previous: LoaderSettings) throws {
    try validate(settings)
    let root = canonical(settings.dataDirectory); let old = canonical(previous.dataDirectory)
    let file = root.appendingPathComponent("settings.json")
    if root == old, let data = try? Data(contentsOf: file), let existing = try? JSONDecoder().decode(LoaderSettings.self, from: data), existing == settings {
        defaults.set(root.path, forKey: "loaderDataDirectory"); return
    }
    if root != old && (child(root, of: old) || child(old, of: root)) { throw LoaderError(message: "Use separate data folders, rather than nesting one inside the other.") }
    if root != old && fm.fileExists(atPath: file.path) {
        // Selecting an existing profile activates it without merging other data.
        let existing = try JSONDecoder().decode(LoaderSettings.self, from: Data(contentsOf: file))
        guard existing.schema == 1, canonical(existing.dataDirectory) == root,
              canonical(existing.sourceApplication) == canonical(settings.sourceApplication), existing.dataMode == settings.dataMode else {
            throw LoaderError(message: "The destination has different Loader settings. Existing data was preserved.")
        }
        defaults.set(root.path, forKey: "loaderDataDirectory"); return
    }
    // Copy user-owned Loader data, keeping the previous directory intact. Runtime copies are regenerated.
    if root != old {
        let migratable = ["plugins", "plugin-data", "plugin-pending", "plugin-backups", "plugin-transactions", "plugin-removals", "preferences", "logs", "cache", "host-home", "host-profiles"]
        for name in migratable where fm.fileExists(atPath: old.appendingPathComponent(name).path) {
            guard !fm.fileExists(atPath: root.appendingPathComponent(name).path) else { throw LoaderError(message: "Migration destination already contains \(name); nothing was overwritten.") }
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for name in migratable where fm.fileExists(atPath: old.appendingPathComponent(name).path) {
            try fm.copyItem(at: old.appendingPathComponent(name), to: root.appendingPathComponent(name))
        }
    }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    if fm.fileExists(atPath: file.path) {
        let backups = root.appendingPathComponent("backups"); try fm.createDirectory(at: backups, withIntermediateDirectories: true)
        try fm.copyItem(at: file, to: backups.appendingPathComponent("settings-\(UUID().uuidString).json"))
    }
    try writeJSON(settings, to: file)
    defaults.set(root.path, forKey: "loaderDataDirectory")
}
func assetDirectory() throws -> URL {
    guard let resource = Bundle.main.resourceURL else { throw LoaderError(message: "Launcher resources are missing.") }
    return resource.appendingPathComponent("Native")
}
let luaResourceNames = ["sv2_extend.lua", "sv2_extend_json.lua", "editor_provider.lua"]
func installLuaResources(_ root: URL, assets: URL, hostData: URL? = nil) throws {
    let directory = root.appendingPathComponent("plugins/lua-extend/lua")
    guard child(canonical(directory.path), of: root) else { throw LoaderError(message: "Lua extension directory resolves outside the Loader data folder.") }
    try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    func install(_ data: Data, to target: URL, owned: Bool = true) throws {
        if let previous = try? Data(contentsOf: target) {
            if previous == data { return }
            guard owned else { throw LoaderError(message: "An existing script uses the Loader entry filename. It was preserved: \(target.path)") }
            let backups = root.appendingPathComponent("backups/lua-extend/\(UUID().uuidString)")
            try fm.createDirectory(at: backups, withIntermediateDirectories: true)
            try fm.copyItem(at: target, to: backups.appendingPathComponent(target.lastPathComponent))
        }
        try data.write(to: target, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }
    for name in luaResourceNames {
        let file = directory.appendingPathComponent(name)
        if name == "sv2_extend.lua", fm.fileExists(atPath: file.path) { continue }
        try install(Data(contentsOf: assets.appendingPathComponent("Lua/\(name)")), to: file)
    }
    let jsDirectory = root.appendingPathComponent("plugins/javascript-extend/js")
    guard child(canonical(jsDirectory.path), of: root) else { throw LoaderError(message: "JavaScript extension directory resolves outside the Loader data folder.") }
    try fm.createDirectory(at: jsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let jsFile = jsDirectory.appendingPathComponent("sv2_extend.js")
    if !fm.fileExists(atPath: jsFile.path) {
        try install(Data(contentsOf: assets.appendingPathComponent("JavaScript/sv2_extend.js")), to: jsFile)
    }
    let scripts = (hostData ?? originalData).appendingPathComponent("scripts")
    try fm.createDirectory(at: scripts, withIntermediateDirectories: true)
    let target = scripts.appendingPathComponent("OpenSV2LoaderRuntime.lua")
    let marker = "-- Open SV2 Loader managed Lua Extend entry."
    let stub = """
    -- Open SV2 Loader managed Lua Extend entry.
    function getClientInfo() return {name='Open SV2 Loader Runtime',author='Open SV2 Loader',category='Open SV2 Loader',versionNumber=2,minEditorVersion=131330} end
    function main()
      local root=os.getenv('OPEN_SV2_LOADER_DATA_DIR')
      if not root then SV:showMessageBox('Open SV2 Loader','Start the editor through Extend Loader.');SV:finish();return end
      package.path=root..'/plugins/lua-extend/lua/?.lua;'..package.path
      dofile(root..'/plugins/lua-extend/lua/editor_provider.lua')
    end
    """ + "\n"
    let previous = (try? String(contentsOf: target, encoding: .utf8))
    try install(Data(stub.utf8), to: target, owned: previous == nil || previous!.hasPrefix(marker))
    for old in try fm.contentsOfDirectory(at: scripts, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
        let name = old.lastPathComponent
        guard name.hasPrefix("OpenSV2"), name.hasSuffix(".lua"), name != "OpenSV2LoaderRuntime.lua",
              (try old.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true,
              let text = try? String(contentsOf: old, encoding: .utf8),
              let first = text.split(separator: "\n", maxSplits: 1).first,
              first.hasPrefix("-- Open SV2 Loader managed "), first.hasSuffix(" entry.") else { continue }
        let backup = root.appendingPathComponent("backups/legacy-script-entries/" + UUID().uuidString)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        try fm.moveItem(at: old, to: backup.appendingPathComponent(name))
    }
    let controlTarget = scripts.appendingPathComponent("OpenSV2ExtendControl.lua")
    let controlMarker = "-- Open SV2 Loader managed Extend control sidebar."
    if let previousControl = try? String(contentsOf: controlTarget, encoding: .utf8), previousControl.hasPrefix(controlMarker) {
        // Preserve the superseded Scripts-section entry while removing its .lua suffix.
        try fm.moveItem(at: controlTarget, to: controlTarget.deletingLastPathComponent().appendingPathComponent("OpenSV2ExtendControl.retired-" + UUID().uuidString))
    }
}
func validateHostDataTree(_ directory: URL) throws {
    if (try directory.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == true { throw LoaderError(message: "Host data contains a symbolic link; the source and existing destination were preserved.") }
    if let entries = fm.enumerator(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
        for case let item as URL in entries {
            if (try item.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == true { throw LoaderError(message: "Host data contains a symbolic link; the source and existing destination were preserved.") }
        }
    }
}
func checkedPrivateDirectory(_ directory: URL, create: Bool) throws {
    var info = stat()
    if lstat(directory.path, &info) != 0 {
        guard errno == ENOENT && create else { throw LoaderError(message: "无法读取工作区目录。") }
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard lstat(directory.path, &info) == 0 else { throw LoaderError(message: "无法创建工作区目录。") }
    }
    guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(), (info.st_mode & 0o022) == 0, canonical(directory.path).path == directory.path else { throw LoaderError(message: "工作区目录不安全，已保留原数据。") }
}
func hostProfile(_ root: URL) throws -> String {
    let directory = root.appendingPathComponent("preferences")
    var info = stat()
    if lstat(directory.path, &info) != 0 { if errno == ENOENT { return "main" }; throw LoaderError(message: "无法读取工作区配置。") }
    try checkedPrivateDirectory(directory, create: false)
    let file = directory.appendingPathComponent("host-profile.json")
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW)
    if fd < 0 { if errno == ENOENT { return "main" }; throw LoaderError(message: "无法读取工作区配置。") }
    defer { close(fd) }
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1, (info.st_mode & 0o022) == 0, info.st_size <= 4096 else { throw LoaderError(message: "工作区配置不安全。") }
    let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], Set(object.keys) == Set(["schema", "id"]), let schema = object["schema"] as? NSNumber, CFGetTypeID(schema) != CFBooleanGetTypeID(), !["f", "d"].contains(String(cString: schema.objCType)), schema == 1, let id = object["id"] as? String, id == "main" || (UUID(uuidString: id)?.uuidString == id) else { throw LoaderError(message: "工作区配置无效。") }
    guard let raw = String(data: data, encoding: .utf8) else { throw LoaderError(message: "工作区配置无效。") }
    let escapedID = NSRegularExpression.escapedPattern(for: id)
    let schemaFirst = #"\A\s*\{\s*"schema"\s*:\s*1\s*,\s*"id"\s*:\s*""# + escapedID + #""\s*\}\s*\z"#
    let idFirst = #"\A\s*\{\s*"id"\s*:\s*""# + escapedID + #""\s*,\s*"schema"\s*:\s*1\s*\}\s*\z"#
    guard raw.range(of: schemaFirst, options: .regularExpression) != nil || raw.range(of: idFirst, options: .regularExpression) != nil else { throw LoaderError(message: "工作区配置无效。") }
    return id
}
func prepareHostData(_ root: URL, profile: String) throws -> URL {
    let parent: URL
    if profile == "main" { parent = root } else {
        let profiles = root.appendingPathComponent("host-profiles"); try checkedPrivateDirectory(profiles, create: true)
        parent = profiles.appendingPathComponent(profile); try checkedPrivateDirectory(parent, create: true)
    }
    let homeDirectory = parent.appendingPathComponent("host-home")
    let relative = "Library/Application Support/Dreamtonics/Synthesizer V Studio 2"
    let marker = homeDirectory.appendingPathComponent(".loader-host-data.json")
    if fm.fileExists(atPath: homeDirectory.path) {
        if profile != "main" { try checkedPrivateDirectory(homeDirectory, create: false) }
        guard canonical(homeDirectory.path).path == homeDirectory.path,
              let object = try JSONSerialization.jsonObject(with: Data(contentsOf: marker)) as? [String: Any],
              object["kind"] as? String == "OpenSV2.host-data.v1", object["schema"] as? Int == 1,
              fm.fileExists(atPath: homeDirectory.appendingPathComponent(relative).path) else { throw LoaderError(message: "Existing host data was not prepared by this Loader; it was preserved.") }
        try validateHostDataTree(homeDirectory)
        return homeDirectory.appendingPathComponent(relative)
    }
    let staging = parent.appendingPathComponent(".host-data-prepare-\(UUID().uuidString)")
    try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let product = staging.appendingPathComponent(relative)
    try fm.createDirectory(at: product, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // Opaque application-data migration; no authentication fields are interpreted.
    for name in profile == "main" ? ["settings", "databases", "dicts", "scripts", "server-translations", "license"] : [] {
        let source = originalData.appendingPathComponent(name), destination = product.appendingPathComponent(name)
        if fm.fileExists(atPath: source.path) {
            try validateHostDataTree(source)
            _ = try run("/bin/cp", ["-cR", source.path, destination.path])
        }
    }
    try validateHostDataTree(staging)
    if let entries = fm.enumerator(at: staging, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey]) {
        for case let item as URL in entries {
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values.isDirectory == true { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.path) }
            else if values.isRegularFile == true {
                let mode = (try fm.attributesOfItem(atPath: item.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
                try fm.setAttributes([.posixPermissions: 0o600 | (mode & 0o100)], ofItemAtPath: item.path)
            }
        }
    }
    var receipt: [String: Any] = ["kind": "OpenSV2.host-data.v1", "schema": 1, "createdAt": ISO8601DateFormatter().string(from: Date())]
    if profile == "main" { receipt["sourceDirectory"] = originalData.path }
    try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]).write(to: staging.appendingPathComponent(".loader-host-data.json"), options: .atomic)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.appendingPathComponent(".loader-host-data.json").path)
    // The final directory must be absent; interrupted staging directories survive.
    try fm.moveItem(at: staging, to: homeDirectory)
    return homeDirectory.appendingPathComponent(relative)
}
func storageBundleIdentifier(root: URL, sourceIdentifier: String, profile: String) -> String {
    let key = "OpenSV2.HostStorage.v1\n" + sourceIdentifier + "\n" + canonical(root.path).path + (profile == "main" ? "" : "\n" + profile)
    return "io.opensv2.extended-host.p" + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
}
func verifyOriginal(_ source: URL) throws {
    _ = try run("/usr/bin/codesign", ["--verify", "--strict", source.path])
    let signature = try run("/usr/bin/codesign", ["-dv", "--verbose=4", source.path])
    guard signature.contains("TeamIdentifier=9DV6HJ52BP") else { throw LoaderError(message: "The source application is not signed by Dreamtonics.") }
}
func prepareRuntime(_ settings: LoaderSettings, profile: String) throws -> RuntimeReceipt {
    try validate(settings)
    let source = canonical(settings.sourceApplication); let root = canonical(settings.dataDirectory)
    try verifyOriginal(source)
    let plistURL = source.appendingPathComponent("Contents/Info.plist")
    guard let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any],
          let executable = info["CFBundleExecutable"] as? String, !executable.contains("/") else { throw LoaderError(message: "Invalid SV2 bundle metadata.") }
    let version = info["CFBundleShortVersionString"] as? String ?? "unknown"
    guard let sourceIdentifier = info["CFBundleIdentifier"] as? String, !sourceIdentifier.isEmpty else { throw LoaderError(message: "The source has no application identifier.") }
    let isolatedHostData = settings.isolateHostData
    let experimentalIdentity = arguments.contains("--experimental-storage-identity") || isolatedHostData
    let hostIdentifier = experimentalIdentity ? storageBundleIdentifier(root: root, sourceIdentifier: sourceIdentifier, profile: profile) : "io.opensv2.extended-host"
    let assets = try assetDirectory()
    var digest = SHA256()
    let fingerprintFiles = [source.appendingPathComponent("Contents/MacOS/\(executable)"), plistURL, source.appendingPathComponent("Contents/_CodeSignature/CodeResources"), assets.appendingPathComponent("loader-launcher"), assets.appendingPathComponent("loader-probe.dylib"), assets.appendingPathComponent("network-plugin.dylib"), assets.appendingPathComponent("sv2-mcp.dylib"), assets.appendingPathComponent("JavaScript/sv2_extend.js")] + luaResourceNames.map { assets.appendingPathComponent("Lua/\($0)") }
    for file in fingerprintFiles {
        digest.update(data: try Data(contentsOf: file, options: .mappedIfSafe))
    }
    if experimentalIdentity { digest.update(data: Data(("OpenSV2.runtime-layout.v2\n" + hostIdentifier + "\n" + String(isolatedHostData)).utf8)) }
    digest.update(data: Data(("OpenSV2.preserve-host-presentation.v2\n" + source.lastPathComponent).utf8))
    let hostDisplayName = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? source.deletingPathExtension().lastPathComponent
    digest.update(data: Data(("OpenSV2.script-http-policy.v1\n" + String(settings.allowScriptHTTPLocal) + "\n" + String(settings.allowScriptHTTPOnline)).utf8))
    let fingerprint = digest.finalize().map { String(format: "%02x", $0) }.joined()
    let runtimes = root.appendingPathComponent("runtimes")
    let destination = runtimes.appendingPathComponent(String(fingerprint.prefix(24)))
    let receiptFile = destination.appendingPathComponent("receipt.json")
    if fm.fileExists(atPath: receiptFile.path), let receipt = try? JSONDecoder().decode(RuntimeReceipt.self, from: Data(contentsOf: receiptFile)), receipt.fingerprint == fingerprint {
        let app = destination.appendingPathComponent(source.lastPathComponent)
        guard receipt.appDirectory == app.path, canonical(app.path).path == app.path else {
            throw LoaderError(message: "受管应用的缓存位置与当前配置不一致。")
        }
        let parked = destination.appendingPathComponent("inactive-contents")
        if fm.fileExists(atPath: parked.path) {
            guard canonical(parked.path).path == parked.path, receipt.hostBundleIdentifier == hostIdentifier else {
                throw LoaderError(message: "停用的缓存不属于当前配置。")
            }
            try fm.createDirectory(at: app, withIntermediateDirectories: true)
            try fm.moveItem(at: parked, to: app.appendingPathComponent("Contents"))
        }
        _ = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", receipt.appDirectory])
        let cachedInfo = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: receipt.appDirectory).appendingPathComponent("Contents/Info.plist")), format: nil) as? [String: Any]
        guard cachedInfo?["CFBundleIdentifier"] as? String == hostIdentifier,
              cachedInfo?["CFBundleName"] as? String == info["CFBundleName"] as? String,
              cachedInfo?["CFBundleDisplayName"] as? String == hostDisplayName,
              cachedInfo?["OpenSV2ScriptHTTPLocal"] as? Bool == settings.allowScriptHTTPLocal,
              cachedInfo?["OpenSV2ScriptHTTPOnline"] as? Bool == settings.allowScriptHTTPOnline,
              !experimentalIdentity || (receipt.hostBundleIdentifier == hostIdentifier && cachedInfo?["OpenSV2LoaderDataDirectory"] as? String == root.path && cachedInfo?["OpenSV2HostDataNamespace"] as? Bool == isolatedHostData) else { throw LoaderError(message: "The cached runtime belongs to another storage identity. It was preserved.") }
        guard (profile == "main" ? cachedInfo?["OpenSV2HostProfile"] == nil : cachedInfo?["OpenSV2HostProfile"] as? String == profile) else { throw LoaderError(message: "受管应用工作区不匹配。") }
        return receipt
    }
    guard !fm.fileExists(atPath: destination.path) else { throw LoaderError(message: "An incomplete runtime already exists. It was preserved for inspection.") }
    try fm.createDirectory(at: runtimes, withIntermediateDirectories: true)
    let staging = runtimes.appendingPathComponent(".prepare-\(UUID().uuidString)")
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    let app = staging.appendingPathComponent(source.lastPathComponent)
    _ = try run("/usr/bin/ditto", [source.path, app.path])
    let macOS = app.appendingPathComponent("Contents/MacOS")
    try fm.moveItem(at: macOS.appendingPathComponent(executable), to: macOS.appendingPathComponent("synthv-studio-original"))
    var edited = info
    edited["CFBundleIdentifier"] = hostIdentifier
    // Keep the vendor's menu/window identity. The managed cache filename and
    // storage bundle identifier are internal details, not user-facing branding.
    edited["CFBundleDisplayName"] = hostDisplayName
    edited["CFBundleExecutable"] = "loader-launcher"
    edited["OpenSV2LoaderDataDirectory"] = root.path
    edited["OpenSV2HostDataNamespace"] = isolatedHostData
    if profile != "main" { edited["OpenSV2HostProfile"] = profile }
    edited["OpenSV2ScriptHTTPLocal"] = settings.allowScriptHTTPLocal
    edited["OpenSV2ScriptHTTPOnline"] = settings.allowScriptHTTPOnline
    try PropertyListSerialization.data(fromPropertyList: edited, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"), options: .atomic)
    try fm.copyItem(at: assets.appendingPathComponent("loader-launcher"), to: macOS.appendingPathComponent("loader-launcher"))
    for (folder, input, output) in [("Frameworks", "loader-probe.dylib", "OpenSV2Loader.dylib"), ("PlugIns", "network-plugin.dylib", "network-plugin.dylib"), ("PlugIns", "sv2-mcp.dylib", "sv2-mcp.dylib")] {
        let directory = app.appendingPathComponent("Contents/\(folder)"); try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(output); try fm.copyItem(at: assets.appendingPathComponent(input), to: target)
        _ = try run("/usr/bin/codesign", ["--force", "--sign", "-", target.path])
    }
    let entitlements: [String: Bool] = ["com.apple.security.cs.allow-jit": true, "com.apple.security.cs.allow-unsigned-executable-memory": true, "com.apple.security.cs.allow-dyld-environment-variables": true, "com.apple.security.cs.disable-library-validation": true]
    let entitlementsFile = staging.appendingPathComponent("entitlements.plist")
    try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0).write(to: entitlementsFile)
    for target in [macOS.appendingPathComponent("synthv-studio-original"), app] {
        _ = try run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", hostIdentifier, "--options", "runtime", "--entitlements", entitlementsFile.path, target.path])
    }
    _ = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    let receipt = RuntimeReceipt(fingerprint: fingerprint, sourceApplication: source.path, sourceVersion: version, appDirectory: destination.appendingPathComponent(source.lastPathComponent).path, createdAt: ISO8601DateFormatter().string(from: Date()), hostBundleIdentifier: hostIdentifier)
    try writeJSON(receipt, to: staging.appendingPathComponent("receipt.json"))
    try fm.moveItem(at: staging, to: destination)
    return receipt
}
enum LaunchChoice {
    case normal, singleLogin, restoreOriginal
}

@MainActor final class LoginWindow: NSObject, NSApplicationDelegate {
    private let host: NSRunningApplication

    init(_ host: NSRunningApplication) { self.host = host }

    @objc private func showHost() { host.activate(options: [.activateIgnoringOtherApps]) }

    @objc private func hostExited(_ notification: Notification) {
        if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, app == host {
            finish()
        }
    }

    @objc private func finish() {
        NSApp.stop(nil)
        // Wake the event loop when termination arrived outside an input event.
        if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(wake, atStart: true)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        finish()
        return .terminateCancel
    }

    func waitForExit() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(hostExited(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "SV 登录"
        let menu = NSMenu()
        menu.addItem(withTitle: "显示本次登录的窗口", action: #selector(showHost), keyEquivalent: "").target = self
        menu.addItem(withTitle: "结束单次登录并恢复原版", action: #selector(finish), keyEquivalent: "").target = self
        item.menu = menu
        NSApp.delegate = self
        defer {
            NSApp.delegate = nil
            center.removeObserver(self)
            NSStatusBar.system.removeStatusItem(item)
        }
        if !host.isTerminated {
            showHost()
            NSApp.run()
        }
    }
}

@MainActor enum LoginDestination {
    private static let scheme = "dreamtonics-svstudio2"
    private static var current: URL? {
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: scheme + ":")!).map { canonical($0.path) }
    }

    static func confirm(_ choice: LaunchChoice, settings: LoaderSettings) -> Bool {
        let alert = NSAlert()
        if choice == .restoreOriginal {
            alert.messageText = "恢复原版接收 SV2 登录？"
            alert.informativeText = "macOS 将使用原版 SV2 打开登录请求。\n\(settings.sourceApplication)"
            alert.addButton(withTitle: "恢复原版")
        } else {
            alert.messageText = "仅在此配置中登录？"
            alert.informativeText = "macOS 会临时将此用户的所有 SV2 登录交给这个窗口。期间请勿在原版或其他配置登录。Loader 将暂存同一配置的旧应用缓存，保留其内容。\n\n看到菜单栏「SV 登录」后再登录。退出此 SV2，或从该菜单提前结束，系统会请求恢复原版。\n\n当前配置\n\(settings.dataDirectory)"
            alert.addButton(withTitle: "开始单次登录")
        }
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func parkOtherCopies(of managed: URL, identifier: String) throws {
        let workspace = NSWorkspace.shared
        let runtimes = managed.deletingLastPathComponent().deletingLastPathComponent()
        let root = runtimes.deletingLastPathComponent()
        let running = workspace.runningApplications.compactMap(\.executableURL)
        for candidate in workspace.urlsForApplications(withBundleIdentifier: identifier) {
            let app = canonical(candidate.path)
            let directory = app.deletingLastPathComponent()
            guard app.path != managed.path, app.path == candidate.standardizedFileURL.path,
                  app.pathExtension == "app", directory.deletingLastPathComponent().path == runtimes.path,
                  let data = try? Data(contentsOf: directory.appendingPathComponent("receipt.json")),
                  let receipt = try? JSONDecoder().decode(RuntimeReceipt.self, from: data),
                  receipt.hostBundleIdentifier == identifier, receipt.appDirectory == app.path,
                  directory.lastPathComponent == String(receipt.fingerprint.prefix(24)),
                  let bundle = Bundle(url: app), bundle.bundleIdentifier == identifier,
                  bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String == "loader-launcher",
                  bundle.object(forInfoDictionaryKey: "OpenSV2LoaderDataDirectory") as? String == root.path,
                  !running.contains(where: { child($0, of: app) }) else { continue }
            let contents = app.appendingPathComponent("Contents")
            guard canonical(contents.path).path == contents.path, try fm.contentsOfDirectory(atPath: app.path) == ["Contents"] else { continue }
            // Launch Services tracks the bundle even when its enclosing folder is renamed.
            let parked = directory.appendingPathComponent("inactive-contents")
            try fm.moveItem(at: contents, to: parked)
            if rmdir(app.path) != 0 {
                try fm.moveItem(at: parked, to: contents)
                throw LoaderError(message: "旧缓存仍在使用。请退出同一配置的旧版 SV2 后重试。")
            }
        }
    }

    private static func waitForSelection(_ application: URL, lookup: () -> URL?) async throws -> Bool {
        // Launch Services can briefly return the previous URL after a bundle moves.
        let deadline = ContinuousClock.now + .seconds(3)
        while lookup().map({ canonical($0.path).path }) != application.path {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    private static func select(_ application: URL) async throws {
        try await NSWorkspace.shared.setDefaultApplication(at: application, toOpenURLsWithScheme: scheme)
        guard try await waitForSelection(application, lookup: { current }) else { throw LoaderError(message: "macOS 未选中指定的 SV2 应用。请检查系统确认提示。") }
    }

    static func perform(_ choice: LaunchChoice, original: URL, managed: URL? = nil, configuration: NSWorkspace.OpenConfiguration? = nil) async throws {
        guard Bundle(url: original)?.bundleIdentifier == "com.dreamtonics.svstudio2.pro" else {
            throw LoaderError(message: "请选择官方 Synthesizer V Studio 2 Pro 应用。")
        }
        let directory = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let lock = open(directory.appendingPathComponent("io.opensv2.extend-loader.login.lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw LoaderError(message: "无法创建单次登录锁。请检查应用支持目录的权限。") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw LoaderError(message: "另一项单次登录正在进行。请先从菜单栏「SV 登录」结束它。")
        }
        if choice == .restoreOriginal {
            if current != original { try await select(original) }
            return
        }
        guard let managed, let configuration, current == original else {
            throw LoaderError(message: "当前接收登录的程序不是所选原版。为保留现有选择，未启用单次登录。如需恢复，请在 Loader 设置中选择「恢复原版」。")
        }
        guard let identifier = Bundle(url: managed)?.bundleIdentifier else {
            throw LoaderError(message: "无法识别受管应用。")
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { !$0.isTerminated }
        guard running.count <= 1 else { throw LoaderError(message: "此配置已打开多个实例。请先只保留一个窗口。") }
        let host: NSRunningApplication
        if let active = running.first {
            host = active
        } else {
            configuration.createsNewApplicationInstance = false
            configuration.activates = false
            host = try await NSWorkspace.shared.openApplication(at: managed, configuration: configuration)
        }
        guard let actual = host.bundleURL, canonical(actual.path) == managed, !host.isTerminated else {
            throw LoaderError(message: "当前配置已在其他版本中打开，或宿主已退出。请退出旧窗口后重试。")
        }
        try parkOtherCopies(of: managed, identifier: identifier)
        let preferred = try await waitForSelection(managed) { NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) }
        guard preferred, !host.isTerminated else {
            throw LoaderError(message: "macOS 仍指向其他 SV2 副本，已保留原版接收登录。请检查同一配置的其他运行副本。")
        }
        guard current == original else { throw LoaderError(message: "登录接收程序已更改，已保留新选择。") }
        do {
            try await select(managed)
            LoginWindow(host).waitForExit()
        } catch {
            try await restoreIfNeeded(original, managed: managed, identifier: identifier)
            throw error
        }
        try await restoreIfNeeded(original, managed: managed, identifier: identifier)
    }

    private static func restoreIfNeeded(_ original: URL, managed: URL, identifier: String) async throws {
        guard let active = current else {
            throw LoaderError(message: "无法确定当前的登录接收程序。请按住 Option 打开 Loader，选择「恢复原版」。")
        }
        // Launch Services may resolve the same profile to an earlier build after the host exits.
        if active != managed {
            let runtimes = managed.deletingLastPathComponent().deletingLastPathComponent()
            guard active.deletingLastPathComponent().deletingLastPathComponent() == runtimes,
                  NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier).contains(where: { canonical($0.path) == active })
            else { return }
        }
        do { try await select(original) }
        catch { throw LoaderError(message: "未能恢复原版接收登录。请按住 Option 打开 Extend Loader，选择「恢复原版」并确认 macOS 提示。\n\(error.localizedDescription)") }
    }
}

@MainActor func settingsDialog(_ previous: LoaderSettings) throws -> (LoaderSettings, LaunchChoice, Bool)? {
    let app = NSApplication.shared; app.setActivationPolicy(.regular); app.finishLaunching(); app.activate(ignoringOtherApps: true)
    let alert = NSAlert(); alert.messageText = "Extend Loader 设置"
    alert.informativeText = "可为 Loader 选择独立数据目录。未隔离宿主数据时，Extend 会把脚本入口安装到原版的脚本目录。"
    if interactiveLaunch {
        alert.addButton(withTitle: "保存并启动")
        alert.addButton(withTitle: "单次登录…")
        alert.addButton(withTitle: "恢复原版…")
    } else {
        alert.addButton(withTitle: "保存")
    }
    alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
    let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
    stack.addArrangedSubview(NSTextField(labelWithString: "官方应用位置"))
    let source = NSTextField(string: previous.sourceApplication); source.frame.size.width = 620; stack.addArrangedSubview(source)
    stack.addArrangedSubview(NSTextField(labelWithString: "Loader 数据目录（默认在原版数据目录旁边）"))
    let directory = NSTextField(string: previous.dataDirectory); directory.frame.size.width = 620; stack.addArrangedSubview(directory)
    let isolation = NSButton(checkboxWithTitle: "隔离宿主应用数据（保留原版数据）", target: nil, action: nil)
    isolation.state = previous.isolateHostData ? .on : .off
    if !LoaderSettings.supportsHostIsolation {
        isolation.title = "Intel Mac 使用原版宿主数据，无法创建独立工作区"
        isolation.state = .off
        isolation.isEnabled = false
    }
    stack.addArrangedSubview(isolation)
    let reset = NSButton(checkboxWithTitle: "回到主工作区（保留独立工作区的数据）", target: nil, action: nil)
    let hasSelection = (try? hostProfile(canonical(previous.dataDirectory))) != "main"
    if hasSelection { stack.addArrangedSubview(reset) }
    let local = NSButton(checkboxWithTitle: "允许扩展脚本请求本机回环服务（localhost / 127.0.0.1 / ::1）", target: nil, action: nil)
    local.state = previous.allowScriptHTTPLocal ? .on : .off; stack.addArrangedSubview(local)
    let online = NSButton(checkboxWithTitle: "允许扩展脚本请求在线及其他网络服务", target: nil, action: nil)
    online.state = previous.allowScriptHTTPOnline ? .on : .off; stack.addArrangedSubview(online)
    stack.addArrangedSubview(NSTextField(labelWithString: "Lua 和 JS 共用以上两项网络设置，下次启动生效。"))
    stack.frame = NSRect(x: 0, y: 0, width: 620, height: hasSelection ? 264 : 230); alert.accessoryView = stack
    let choice: LaunchChoice
    switch alert.runModal() {
    case .alertFirstButtonReturn: choice = .normal
    case .alertSecondButtonReturn where interactiveLaunch: choice = .singleLogin
    case .alertThirdButtonReturn where interactiveLaunch: choice = .restoreOriginal
    default: return nil
    }
    let root = canonical(directory.stringValue)
    let edited = LoaderSettings(sourceApplication: canonical(source.stringValue).path, dataMode: root == canonical(alongsideData.path) ? "alongside-original-data" : "independent", dataDirectory: root.path, scriptHTTPLocal: local.state == .on, scriptHTTPOnline: online.state == .on, hostDataNamespace: isolation.state == .on)
    return (edited, choice, reset.state == .on)
}
func applyRuntimeOptions(_ settings: inout LoaderSettings) throws {
    for (option, local) in [("--script-http-local", true), ("--script-http-online", false)] {
        if let i = arguments.firstIndex(of: option) {
            guard i + 1 < arguments.count, ["allow", "deny"].contains(arguments[i + 1]) else { throw LoaderError(message: "\(option) requires allow or deny.") }
            if local { settings.scriptHTTPLocal = arguments[i + 1] == "allow" }
            else { settings.scriptHTTPOnline = arguments[i + 1] == "allow" }
        }
    }
    let isolation = arguments.contains("--isolate-host-data") || arguments.contains("--experimental-host-data")
    guard !(isolation && arguments.contains("--legacy-host-data")) else { throw LoaderError(message: "Choose either isolated or legacy host data.") }
    if isolation { settings.hostDataNamespace = true }
    if arguments.contains("--legacy-host-data") { settings.hostDataNamespace = false }
}
@MainActor func main() async throws {
    var settings = try currentSettings(); let previous = settings
    var choice = LaunchChoice.normal
    var resetWorkspace = false
    let firstIntelLaunch = !LoaderSettings.supportsHostIsolation && !fm.fileExists(atPath: canonical(previous.dataDirectory).appendingPathComponent("settings.json").path)
    if arguments.contains("--settings") || (arguments.isEmpty && (firstIntelLaunch || NSEvent.modifierFlags.contains(.option))) {
        guard let edited = try settingsDialog(settings) else { return }
        (settings, choice, resetWorkspace) = edited
    }
    if let i = arguments.firstIndex(of: "--data-dir"), i + 1 < arguments.count {
        settings.dataDirectory = canonical(arguments[i + 1]).path
        settings.dataMode = canonical(settings.dataDirectory) == canonical(alongsideData.path) ? "alongside-original-data" : "independent"
    }
    if arguments.contains("--alongside-data") { settings.dataDirectory = alongsideData.path; settings.dataMode = "alongside-original-data" }
    if let i = arguments.firstIndex(of: "--source-app"), i + 1 < arguments.count { settings.sourceApplication = canonical(arguments[i + 1]).path }
    try applyRuntimeOptions(&settings)
    if arguments.contains("--status") {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(settings), as: UTF8.self)); return
    }
    if choice != .normal {
        guard LoginDestination.confirm(choice, settings: settings) else { return }
        if choice == .restoreOriginal {
            let original = canonical(settings.sourceApplication)
            try verifyOriginal(original)
            try await LoginDestination.perform(choice, original: original)
            return
        }
    }
    if settings.isolateHostData && !LoaderSettings.supportsHostIsolation {
        throw LoaderError(message: "Intel Mac 不支持隔离宿主数据。请按住 Option 打开设置，确认使用原版数据后再启动。")
    }
    if resetWorkspace && canonical(settings.dataDirectory).path != canonical(previous.dataDirectory).path {
        throw LoaderError(message: "请先选定数据目录，再在该目录中切回主工作区。")
    }
    try saveSettings(settings, previous: previous)
    settings = try currentSettings() // Existing destinations keep their own settings unless explicitly overridden.
    let selected = settings
    try applyRuntimeOptions(&settings)
    if settings != selected { try saveSettings(settings, previous: selected) }
    if arguments.contains("--configure-only") { print(settings.dataDirectory); return }
    let root = canonical(settings.dataDirectory)
    if settings.isolateHostData && !LoaderSettings.supportsHostIsolation { throw LoaderError(message: "所选配置要求隔离宿主数据，Intel Mac 无法使用。") }
    if resetWorkspace {
        let preferences = root.appendingPathComponent("preferences")
        try checkedPrivateDirectory(preferences, create: false)
        let file = preferences.appendingPathComponent("host-profile.json")
        let data = try JSONSerialization.data(withJSONObject: ["schema": 1, "id": "main"])
        try data.write(to: file, options: .atomic)
    }
    let profile = try hostProfile(root)
    guard profile == "main" || settings.isolateHostData else { throw LoaderError(message: "独立工作区需要启用宿主数据隔离。") }
    let nativeData = settings.isolateHostData ? try prepareHostData(root, profile: profile) : nil
    if let nativeData = nativeData { try installLuaResources(root, assets: assetDirectory(), hostData: nativeData) }
    let receipt = try prepareRuntime(settings, profile: profile)
    if arguments.contains("--prepare-only") { print(receipt.appDirectory); return }
    let targetRuntime = canonical(receipt.appDirectory)
    let runtimeDirectory = root.appendingPathComponent("runtimes")
    if NSWorkspace.shared.runningApplications.contains(where: { app in
        guard !app.isTerminated, let url = app.bundleURL else { return false }
        let running = canonical(url.path)
        return child(running, of: runtimeDirectory) && running != targetRuntime
    }) { throw LoaderError(message: "另一工作区的宿主正在运行，请先正常退出后重试。") }
    if nativeData == nil { try installLuaResources(root, assets: assetDirectory()) }
    for name in ["logs", "plugins", "plugins/network-probe", "plugins/network-probe/data"] { try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
    if interactiveLaunch {
        let configuration = NSWorkspace.OpenConfiguration()
        var environment = ProcessInfo.processInfo.environment
        environment["OPEN_SV2_LOADER_DATA_DIR"] = root.path
        configuration.environment = environment
        let target = canonical(receipt.appDirectory)
        if choice == .singleLogin {
            let original = canonical(settings.sourceApplication)
            let expected = root.appendingPathComponent("runtimes").appendingPathComponent(String(receipt.fingerprint.prefix(24))).appendingPathComponent(original.lastPathComponent)
            guard target.path == expected.path, receipt.sourceApplication == original.path else {
                throw LoaderError(message: "受管应用与当前配置不一致，未启用单次登录。")
            }
            NSApp.setActivationPolicy(.accessory)
            try await LoginDestination.perform(choice, original: original, managed: target, configuration: configuration)
            return
        }
        if let host = NSWorkspace.shared.runningApplications.first(where: { app in
            !app.isTerminated && app.bundleURL.map { canonical($0.path) } == target
        }) {
            host.activate(options: [.activateIgnoringOtherApps])
            return
        }
        configuration.createsNewApplicationInstance = true
        _ = try await NSWorkspace.shared.openApplication(at: target, configuration: configuration)
        return
    }
    setenv("OPEN_SV2_LOADER_DATA_DIR", root.path, 1)
    let logfile = root.appendingPathComponent("logs/last-launch.log")
    let descriptor = open(logfile.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    if descriptor >= 0 { dup2(descriptor, STDERR_FILENO); close(descriptor) }
    let executable = URL(fileURLWithPath: receipt.appDirectory).appendingPathComponent("Contents/MacOS/loader-launcher").path
    fputs("EXTEND_LOADER pid=\(getpid()) data=\(root.path) exec-managed-host\n", stderr)
    let arg = strdup(executable); var argv: [UnsafeMutablePointer<CChar>?] = [arg, nil]
    executable.withCString { path in argv.withUnsafeMutableBufferPointer { buffer in _ = execv(path, buffer.baseAddress!) } }
    throw LoaderError(message: "Unable to start SV2: \(String(cString: strerror(errno)))")
}
do { try await main() } catch {
    fputs("Extend Loader: \(error.localizedDescription)\n", stderr)
    if arguments.contains("--settings") || !arguments.contains(where: { $0.hasPrefix("--") }) {
        let app = NSApplication.shared; app.setActivationPolicy(.regular); app.finishLaunching(); app.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.messageText = "Extend Loader 启动失败"; alert.informativeText = error.localizedDescription; alert.runModal()
    }
    exit(1)
}
