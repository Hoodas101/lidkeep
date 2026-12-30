import Foundation

// MARK: - 精简版多语言加载器（从 Resources/l10n/*.json 按需加载，替代 3,492 行 L10n*.swift）

enum L10n {
    static let supported = ["zh", "en", "ja", "ko", "de", "fr", "es"]
    private static var cache: [String: [String: String]] = [:]
    private static let lock = NSLock()

    static var lang: String {
        if let v = ProcessInfo.processInfo.environment["LIDKEEP_LANG"], let m = normalize(v) { return m }
        if let v = configuredLang(), let m = normalize(v) { return m }
        return systemPreferred() ?? "en"
    }

    static var isChinese: Bool { lang == "zh" }
    static var needsWordSeparator: Bool { !["zh", "ja"].contains(lang) }
    static var langList: String { "auto/" + supported.joined(separator: "/") }

    static func displayName(_ code: String) -> String {
        switch code {
        case "auto": return L("跟随系统")
        case "zh":   return L("中文")
        case "en":   return L("英文")
        case "ja":   return L("日文")
        case "ko":   return L("韩文")
        case "de":   return L("德文")
        case "fr":   return L("法文")
        case "es":   return L("西班牙文")
        default:     return code
        }
    }

    static func normalize(_ raw: String) -> String? {
        let s = raw.lowercased().replacingOccurrences(of: "_", with: "-")
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("zh") { return "zh" }
        return supported.first { $0 != "zh" && (s == $0 || s.hasPrefix($0 + "-")) }
    }

    static func table(_ code: String) -> [String: String] {
        guard code != "zh" else { return [:] }
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[code] { return hit }
        let loaded = loadJSON(code) ?? [:]
        cache[code] = loaded
        return loaded
    }

    private static func loadJSON(_ code: String) -> [String: String]? {
        var candidates: [URL] = []
        if let envDir = ProcessInfo.processInfo.environment["LIDKEEP_L10N_DIR"], !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: envDir).appendingPathComponent("\(code).json"))
        }
        if let bundled = Bundle.main.url(forResource: code, withExtension: "json", subdirectory: "l10n") {
            candidates.append(bundled)
        }
        let execDir = URL(fileURLWithPath: CommandLine.arguments.first ?? "").resolvingSymlinksInPath().deletingLastPathComponent()
        candidates.append(execDir.appendingPathComponent("../Resources/l10n/\(code).json"))
        candidates.append(execDir.appendingPathComponent("../share/lidkeep/l10n/\(code).json"))
        candidates.append(execDir.appendingPathComponent("Resources/l10n/\(code).json"))
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/l10n/\(code).json"))
        candidates.append(URL(fileURLWithPath: "/Applications/LidKeep.app/Contents/Resources/l10n/\(code).json"))
        candidates.append(URL(fileURLWithPath: "/opt/homebrew/share/lidkeep/l10n/\(code).json"))

        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
                return dict
            }
        }
        return nil
    }

    private static func configuredLang() -> String? {
        let p = configFile
        guard let d = FileManager.default.contents(atPath: p),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let s = o["lang"] as? String else { return nil }
        return s.lowercased() == "auto" ? nil : normalize(s)
    }

    private static func systemPreferred() -> String? {
        var list = (CFPreferencesCopyAppValue("AppleLanguages" as CFString,
                                              kCFPreferencesAnyApplication) as? [String]) ?? []
        if list.isEmpty { list = Locale.preferredLanguages }
        for l in list { if let m = normalize(l) { return m } }
        if !list.isEmpty { return nil }
        if let code = Locale.current.language.languageCode?.identifier { return normalize(code) }
        return nil
    }
}

/// 三级降级查表：当前语言 → 英文 → 中文原文（保持与原 L10n 完全一致的接口与行为）
func L(_ zh: String) -> String {
    let cur = L10n.lang
    if cur == "zh" { return zh }
    if let v = L10n.table(cur)[zh] { return v }
    return L10n.table("en")[zh] ?? zh
}

func inactiveMarker(_ reason: String) -> String {
    L("（未生效：") + reason + L("）")
}
