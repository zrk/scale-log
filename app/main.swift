// Scale Log — background app for the Mi Body Composition Scale 2 and the Mi Smart Scale 2.
// Listens to the scale's Bluetooth broadcasts, logs each weigh-in's raw readings, and shows a
// dashboard (optionally with history imported from a Zepp export).
// Data: ~/Library/Application Support/ScaleLog (override with SCALELOG_DIR).
// MIT License — see LICENSE.
import AppKit
import CoreBluetooth
import ServiceManagement
import UniformTypeIdentifiers
import UserNotifications
import WebKit

let dataDir = ProcessInfo.processInfo.environment["SCALELOG_DIR"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ScaleLog")
let profilesURL = dataDir.appendingPathComponent("profiles.json")
let historyURL = dataDir.appendingPathComponent("history.csv")
let logURL = dataDir.appendingPathComponent("weighins.csv")
let dashURL = dataDir.appendingPathComponent("dashboard.html")
let measuresURL = dataDir.appendingPathComponent("measurements.csv")  // waist/hip/neck, typed in by hand
let notesURL = dataDir.appendingPathComponent("notes.json")            // tags/notes per weigh-in
let scalesURL = dataDir.appendingPathComponent("scales.json")          // which scales are the user's
let MFIELDS = ["date", "person", "waist", "hip", "neck"]
// The log keeps only what the scale measured; the dashboard derives everything else
// with published formulas (see dashboard_template.html), so formulas can change without
// rewriting history.
let FIELDS = ["scale_time", "logged_at", "person", "weight", "impedance", "raw"]
let DELETED = "deleted"  // person of a log row deleted on the dashboard

// MARK: - Profiles

struct Profile: Codable {
    var name: String; var height: Double; var birth: String; var male: Bool; var last_weight: Double
    var activity: String?; var goal_weight: Double?
}
struct Config: Codable {
    var match_kg: Double; var profiles: [Profile]
    var remind_days: Int?; var time_zone: String?; var lang: String?
}
/// English or Turkish, as chosen on the dashboard.
let defaultTZ = TimeZone.current.identifier  // the scale itself stamps UTC; shown in this zone unless time_zone is set

// MARK: - Translations
// English is built in. Other languages are optional files: <data folder>/translations/<code>.json
//   {"_name": "Deutsch", "_locale": "de-DE", "_decimal_comma": true, "strings": {"English text": "translation", ...}}
let translationsDir = dataDir.appendingPathComponent("translations")
func loadTranslations() -> [String: Any] {
    var out: [String: Any] = [:]
    for u in (try? FileManager.default.contentsOfDirectory(at: translationsDir, includingPropertiesForKeys: nil)) ?? []
    where u.pathExtension == "json" {
        if let o = try? JSONSerialization.jsonObject(with: Data(contentsOf: u)) { out[u.deletingPathExtension().lastPathComponent] = o }
    }
    return out
}
/// Translate an English string (with {name} placeholders) into the chosen language, if a file provides it.
func T(_ en: String, _ v: [String: String] = [:]) -> String {
    var s = en
    if let lang = loadConfig().lang, lang != "en",
       let pack = loadTranslations()[lang] as? [String: Any], let strings = pack["strings"] as? [String: String],
       let t = strings[en] { s = t }
    for (k, x) in v { s = s.replacingOccurrences(of: "{\(k)}", with: x) }
    return s
}

func loadConfig() -> Config {
    (try? JSONDecoder().decode(Config.self, from: Data(contentsOf: profilesURL)))
        ?? Config(match_kg: 6, profiles: [])
}
func saveConfig(_ c: Config) {
    let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
    try? e.encode(c).write(to: profilesURL, options: .atomic)
}

/// Bluetooth ids of the scales the user has (`mine`) and of the ones to ignore (`other`).
struct Scales: Codable {
    var mine: [String] = [], other: [String] = []
}
func loadScales() -> Scales {
    (try? JSONDecoder().decode(Scales.self, from: Data(contentsOf: scalesURL))) ?? Scales()
}
func saveScales(_ s: Scales) {
    let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
    try? e.encode(s).write(to: scalesURL, options: .atomic)
}

// MARK: - Packets

struct Reading {
    var time: String; var weight: Double; var kg: Bool; var impedance: Int?
    var stabilized: Bool; var removed: Bool; var raw: String
    var weightOnly = false
    var phase: String { stabilized && !weightOnly ? "measuring" : "weighing" }  // for the live weigh-in screen
}

func decode(_ d: Data) -> Reading? {
    switch d.count {
    case 13: return decodeBodyScale([UInt8](d))
    case 10: return decodeSmartScale([UInt8](d))
    default: return nil
    }
}

/// Seven clock bytes: year (little-endian), month, day, hour, minute, second.
func clockString(_ b: ArraySlice<UInt8>) -> String {
    let v = b.map(Int.init)
    return String(format: "%04d-%02d-%02d %02d:%02d:%02d", v[0] | v[1] << 8, v[2], v[3], v[4], v[5], v[6])
}

/// Mi Smart Scale 2 (XMTZC04HM): no impedance, and nobody sets its clock, so the time is the Mac's.
func decodeSmartScale(_ b: [UInt8]) -> Reading {
    let raw = Double(Int(b[1]) | Int(b[2]) << 8)
    let kg = b[0] & 0x11 == 0
    return Reading(time: scaleFmt.string(from: Date()), weight: kg ? raw / 200 : raw / 100, kg: kg,
                   impedance: nil, stabilized: b[0] & 0x20 != 0, removed: b[0] & 0x80 != 0,
                   raw: b.map { String(format: "%02x", $0) }.joined(), weightOnly: true)
}

/// Mi Body Composition Scale 2 (XMTZC05HM)
func decodeBodyScale(_ b: [UInt8]) -> Reading {
    let time = clockString(b[2..<9])
    let imp = Int(b[9]) | Int(b[10]) << 8
    let raw = Double(Int(b[11]) | Int(b[12]) << 8)
    let lbs = b[0] & 0x01 != 0, catty = b[1] & 0x40 != 0
    return Reading(time: time, weight: (lbs || catty) ? raw / 100 : raw / 200, kg: !(lbs || catty),
                   impedance: b[1] & 0x02 != 0 ? imp : nil, stabilized: b[1] & 0x20 != 0,
                   removed: b[1] & 0x80 != 0, raw: b.map { String(format: "%02x", $0) }.joined())
}

let scaleFmt: DateFormatter = {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
}()
func scaleDate(_ s: String) -> Date { scaleFmt.date(from: s.replacingOccurrences(of: "T", with: " ")) ?? .distantPast }
/// A scale_time (UTC) in the Mac's time zone.
func localTime(_ s: String) -> String {
    let f = DateFormatter(); f.locale = scaleFmt.locale; f.dateFormat = scaleFmt.dateFormat
    return f.string(from: scaleDate(s))
}

// MARK: - CSV

func readCSV(_ url: URL) -> [[String: String]] {
    guard var text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
    var lines = text.split(whereSeparator: \.isNewline).map(String.init)
    guard !lines.isEmpty else { return [] }
    let head = lines.removeFirst().components(separatedBy: ",")
    return lines.map { line in
        let v = line.components(separatedBy: ",")
        return Dictionary(uniqueKeysWithValues: head.enumerated().map { ($1, $0 < v.count ? v[$0] : "") })
    }
}

/// Rewrites a CSV in its own column order: `f` returns the row to keep (changed or not), or nil to drop it.
func rewriteCSV(_ url: URL, _ f: ([String: String]) -> [String: String]?) {
    guard var text = try? String(contentsOf: url, encoding: .utf8) else { return }
    if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
    guard let head = text.split(whereSeparator: \.isNewline).first.map({ String($0).components(separatedBy: ",") }) else { return }
    let rows = readCSV(url).compactMap(f)
    let out = ([head.joined(separator: ",")] + rows.map { r in head.map { r[$0] ?? "" }.joined(separator: ",") })
        .joined(separator: "\n") + "\n"
    try? out.write(to: url, atomically: true, encoding: .utf8)
}

// MARK: - Weigh-in logger (port of miscale_logger.py)

func weighinNotice(_ row: [String: String], people: Bool) -> (title: String, body: String) {
    let weight = "\(row["weight"] ?? "") kg"
    return (people ? "\(row["person"] ?? ""): \(weight)" : weight, T("Weigh-in saved"))
}

func kgText(_ w: Double) -> String { String(format: "%.2f", w) }

func unknownScaleNotice(_ r: Reading) -> (title: String, body: String) {
    (T("Not saved: {w} kg", ["w": kgText(r.weight)]), T("This came from an unknown scale. Click here if it is yours."))
}

/// What the open dashboard gets about a logged weigh-in.
func weighinEvent(_ row: [String: String], people: Bool) -> [String: Any] {
    if people && row["person"] == "other" {   // matches no one: say so
        return ["phase": "nomatch", "weight": Double(row["weight"] ?? "") ?? 0] }
    var r: [String: Any] = ["t": (row["scale_time"] ?? "").replacingOccurrences(of: " ", with: "T"),
                            "p": row["person"] ?? "", "s": "logger", "visceral": NSNull()]
    for k in ["weight", "impedance"] { r[k] = Double(row[k] ?? "") ?? NSNull() }
    return ["phase": "done", "row": r]
}

class Logger {
    var lastPacket = Data()
    var cfg = loadConfig()
    var done = Set<String>()
    var pending: [String: (Reading, Date)] = [:]
    var logged: [(Double, Date)] = []
    var onLog: (([String: String]) -> Void)?

    init() {
        for r in readCSV(logURL) {
            done.insert(r["scale_time"] ?? "")
            logged.append((Double(r["weight"] ?? "") ?? 0, scaleDate(r["scale_time"] ?? "")))
        }
    }

    /// The scale repeats its last packet for about 20 minutes, and its clock restarts with every battery
    /// change, so only the weight as the csv keeps it and the Mac's time tell a repeat from a new weigh-in.
    func handleWeightOnly(_ r: Reading) {
        let t = scaleDate(r.time), kg = { String(format: "%.2f", $0 as Double) }
        guard r.kg, r.weight >= 10, r.stabilized, !logged.contains(where: {
            kg($0.0) == kg(r.weight) && abs(t.timeIntervalSince($0.1)) < 3600 }) else { return }
        write(r)
    }

    func handle(_ r: Reading) {
        if r.weightOnly { return handleWeightOnly(r) }
        guard r.kg, r.weight >= 10, !done.contains(r.time) else { return }
        let t = scaleDate(r.time)
        if logged.contains(where: { $0.0 == r.weight && abs(t.timeIntervalSince($0.1)) < 120 }) {
            done.insert(r.time); return
        }
        if r.stabilized, let imp = r.impedance, imp > 0 {
            write(r)
        } else if r.stabilized && !r.removed {
            pending[r.time] = (r, Date())
        } else if r.removed && r.stabilized {
            let same = pending.values.map(\.0).filter {
                $0.weight == r.weight && abs(t.timeIntervalSince(scaleDate($0.time))) < 120 }
            write(same.last ?? r)
            done.insert(r.time)
        }
    }

    func flushStale(after seconds: TimeInterval) {
        // write() can hand the rest of `pending` over to another logger (App.adopt)
        for (t, (r, seen)) in pending where pending[t] != nil && Date().timeIntervalSince(seen) > seconds { write(r) }
    }

    /// False when the row did not reach the file.
    func append(_ row: [String: String]) -> Bool {
        let line = FIELDS.map { row[$0] ?? "" }.joined(separator: ",") + "\n"
        do {
            guard FileManager.default.fileExists(atPath: logURL.path) else {
                try (FIELDS.joined(separator: ",") + "\n" + line).write(to: logURL, atomically: true, encoding: .utf8)
                return true
            }
            let h = try FileHandle(forWritingTo: logURL)
            defer { try? h.close() }
            try h.seekToEnd(); try h.write(contentsOf: Data(line.utf8))
            return true
        } catch { return false }
    }

    func note(_ r: Reading) {
        done.insert(r.time); pending[r.time] = nil
        logged.append((r.weight, scaleDate(r.time)))
    }

    /// False when the weigh-in did not reach the csv.
    @discardableResult func write(_ r: Reading) -> Bool {
        cfg = loadConfig()  // pick up profile edits made while running
        let w = r.weight
        var row: [String: String] = ["scale_time": r.time, "weight": kgText(w),
                                     "impedance": r.impedance.flatMap { $0 > 0 ? String($0) : nil } ?? "",
                                     "raw": r.raw, "person": "other"]
        let iso = DateFormatter(); iso.locale = Locale(identifier: "en_US_POSIX"); iso.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        row["logged_at"] = iso.string(from: Date())
        if let i = cfg.profiles.indices.min(by: { abs(cfg.profiles[$0].last_weight - w) < abs(cfg.profiles[$1].last_weight - w) }),
           abs(cfg.profiles[i].last_weight - w) <= cfg.match_kg {
            row["person"] = cfg.profiles[i].name
            cfg.profiles[i].last_weight = w
            saveConfig(cfg)
        }
        let saved = append(row)
        note(r)
        if saved { onLog?(row) }
        return saved
    }
}

/// A scale that is not the user's (yet). It has its own state, so its packets cannot disturb the user's scale,
/// and its weigh-ins wait here instead of going to the csv.
final class Guest: Logger {
    let id: String, onWait: (Guest) -> Void
    var waiting: [Reading] = [], lastWait = Date.distantPast

    init(id: String, onWait: @escaping (Guest) -> Void) {
        self.id = id; self.onWait = onWait
        super.init()
    }

    override func write(_ r: Reading) -> Bool {
        note(r)
        waiting.append(r); lastWait = Date()
        onWait(self)
        return false
    }
}

// MARK: - Dashboard data (port of dashboard.py load/build)

/// The log rows the dashboard shows. "other" matched none of the people; with no people saved there was nobody to match.
func shownRows(_ log: [[String: String]], people: [String]) -> [[String: String]] {
    log.filter { $0["person"] != DELETED && (people.isEmpty || $0["person"] != "other") }
}

func buildDashboard() -> String {
    let profiles = loadConfig().profiles
    let people = profiles.map(\.name)
    let cols = ["weight", "impedance", "fat_pct"]  // fat_pct: Zepp's, only to recover impedance for Zepp rows
    var logged: [[String: String]] = []
    for r in shownRows(readCSV(logURL), people: people) {
        var d = r; d["time"] = r["scale_time"]?.replacingOccurrences(of: " ", with: "T"); d["source"] = "logger"
        logged.append(d)
    }
    let hist = readCSV(historyURL).filter { h in
        let t = scaleDate(h["time"] ?? ""), w = Double(h["weight"] ?? "") ?? 0
        return !logged.contains { l in
            l["person"] == h["person"] && abs((Double(l["weight"] ?? "") ?? 0) - w) <= 0.3
                && abs(scaleDate(l["time"] ?? "").timeIntervalSince(t)) <= 300 }
    }
    let rows = (hist + logged).sorted { ($0["time"] ?? "") < ($1["time"] ?? "") }
    let data: [[String: Any]] = rows.map { r in
        var d: [String: Any] = ["t": r["time"] ?? "", "p": r["person"] ?? "", "s": r["source"] ?? ""]
        for c in cols { d[c] = Double(r[c] ?? "") ?? NSNull() }
        return d
    }
    let cfg = loadConfig()
    let profJS: [[String: Any]] = profiles.map { ["name": $0.name, "height": $0.height, "birth": $0.birth, "male": $0.male,
                                                  "activity": $0.activity ?? NSNull(), "goal_weight": $0.goal_weight ?? NSNull()] }
    let measures: [[String: Any]] = readCSV(measuresURL).map { r in
        var d: [String: Any] = ["date": r["date"] ?? "", "p": r["person"] ?? ""]
        for k in ["waist", "hip", "neck"] { d[k] = Double(r[k] ?? "") ?? NSNull() }
        return d }
    let settings: [String: Any] = ["tz": cfg.time_zone ?? defaultTZ, "remind_days": cfg.remind_days ?? 3, "lang": cfg.lang ?? "en"]
    let js = { (o: Any) in String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)!
        .replacingOccurrences(of: "</", with: "<\\/") }
    let built = ISO8601DateFormatter()
    let tplURL = Bundle.main.url(forResource: "dashboard_template", withExtension: "html")!
    let html = (try! String(contentsOf: tplURL, encoding: .utf8))
        .replacingOccurrences(of: "__DATA__", with: js(data))
        .replacingOccurrences(of: "__PEOPLE__", with: js(people.isEmpty ? ["other"] : people))
        .replacingOccurrences(of: "__PROFILES__", with: js(profJS))
        .replacingOccurrences(of: "__MEASURES__", with: js(measures))
        .replacingOccurrences(of: "__NOTES__", with: js(loadNotes()))
        .replacingOccurrences(of: "__SETTINGS__", with: js(settings))
        .replacingOccurrences(of: "__TRANSLATIONS__", with: js(loadTranslations()))
        .replacingOccurrences(of: "__BUILT__", with: built.string(from: Date()))
    try? html.write(to: dashURL, atomically: true, encoding: .utf8)
    return html
}

// MARK: - Manual data saved from the page

func loadNotes() -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(contentsOf: notesURL))) as? [String: Any] ?? [:]
}
func num(_ v: Any?) -> String { (v as? NSNumber).map { String(format: "%g", $0.doubleValue) } ?? "" }

/// Messages from the page: window.webkit.messageHandlers.scalelog.postMessage({action, ...})
func applyPageMessage(_ m: [String: Any]) {
    switch m["action"] as? String {
    case "addMeasurement", "deleteMeasurement":
        let date = m["date"] as? String ?? "", person = m["person"] as? String ?? ""
        guard date.count == 10, !person.isEmpty else { return }
        var rows = readCSV(measuresURL).filter { !($0["date"] == date && $0["person"] == person) }
        if m["action"] as? String == "addMeasurement" {
            rows.append(["date": date, "person": person, "waist": num(m["waist"]), "hip": num(m["hip"]), "neck": num(m["neck"])])
        }
        rows.sort { ($0["date"] ?? "", $0["person"] ?? "") < ($1["date"] ?? "", $1["person"] ?? "") }
        let text = ([MFIELDS.joined(separator: ",")] + rows.map { r in MFIELDS.map { r[$0] ?? "" }.joined(separator: ",") })
            .joined(separator: "\n") + "\n"
        try? text.write(to: measuresURL, atomically: true, encoding: .utf8)
    case "setProfile":
        var c = loadConfig()
        guard let i = c.profiles.firstIndex(where: { $0.name == m["name"] as? String }) else { return }
        if m.keys.contains("activity") { c.profiles[i].activity = m["activity"] as? String }
        if m.keys.contains("goal_weight") { c.profiles[i].goal_weight = (m["goal_weight"] as? NSNumber)?.doubleValue }
        saveConfig(c)
    case "setSettings":
        var c = loadConfig()
        if let d = m["remind_days"] as? NSNumber { c.remind_days = max(0, d.intValue) }
        if let l = m["lang"] as? String, l == "en" || loadTranslations()[l] != nil { c.lang = l }
        saveConfig(c)
    case "setPerson":
        guard let name = m["name"] as? String, !name.isEmpty, name != "other", name != DELETED, !name.contains(","),
              let h = (m["height"] as? NSNumber)?.doubleValue, let birth = m["birth"] as? String,
              let male = m["male"] as? Bool, let w = (m["last_weight"] as? NSNumber)?.doubleValue else { return }
        var c = loadConfig()
        if let i = c.profiles.firstIndex(where: { $0.name == name }) {
            c.profiles[i].height = h; c.profiles[i].birth = birth; c.profiles[i].male = male; c.profiles[i].last_weight = w
        } else {
            c.profiles.append(Profile(name: name, height: h, birth: birth, male: male, last_weight: w))
        }
        saveConfig(c)
    case "deletePerson":
        var c = loadConfig()
        c.profiles.removeAll { $0.name == m["name"] as? String }
        saveConfig(c)
    case "deleteWeighin":
        // The log row is kept, marked "deleted", so the logger still knows that reading and won't log it
        // again when the scale rebroadcasts it. A Zepp row in history is removed, with any copy of a
        // logged weigh-in that the dashboard was hiding behind it.
        guard let t = m["t"] as? String, let p = m["p"] as? String, !p.isEmpty else { return }
        let at = scaleDate(t)
        rewriteCSV(logURL) { r in
            var r = r
            if r["person"] == p && r["scale_time"]?.replacingOccurrences(of: " ", with: "T") == t { r["person"] = DELETED }
            return r
        }
        rewriteCSV(historyURL) { r in
            r["person"] == p && abs(scaleDate(r["time"] ?? "").timeIntervalSince(at)) <= 300 ? nil : r
        }
        var notes = loadNotes()
        notes["\(t)|\(p)"] = nil
        if let d = try? JSONSerialization.data(withJSONObject: notes, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: notesURL, options: .atomic)
        }
    case "setNote":
        guard let key = m["key"] as? String else { return }
        var notes = loadNotes()
        if let n = m["note"] as? [String: Any] { notes[key] = n } else { notes[key] = nil }
        if let d = try? JSONSerialization.data(withJSONObject: notes, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: notesURL, options: .atomic)
        }
    default: break
    }
}

/// People who have gone `remind_days` without a weigh-in and are past their usual weigh-in hour.
func overduePeople(now: Date = Date()) -> [(String, Int)] {
    let c = loadConfig(), limit = c.remind_days ?? 3
    guard limit > 0 else { return [] }
    var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: c.time_zone ?? defaultTZ) ?? .current
    var times: [String: [Date]] = [:]
    for r in readCSV(historyURL) { times[r["person"] ?? "", default: []].append(scaleDate(r["time"] ?? "")) }
    for r in readCSV(logURL) { times[r["person"] ?? "", default: []].append(scaleDate(r["scale_time"] ?? "")) }
    return c.profiles.compactMap { p in
        guard let ts = times[p.name]?.sorted(), let last = ts.last else { return nil }
        let days = Int(now.timeIntervalSince(last) / 86400)
        let hours = ts.suffix(20).map { cal.component(.hour, from: $0) }.sorted()
        let usual = hours[hours.count / 2]
        return days >= limit && cal.component(.hour, from: now) >= usual ? (p.name, days) : nil
    }
}

// MARK: - Zepp import

/// Reads a Zepp data export (the folder containing BODY/*.csv) into history.csv. Zepp tags each
/// weigh-in with the height of the account member it belongs to; that height picks the person.
/// Returns (imported, skipped heights) or nil when no BODY csv is found.
func importZepp(_ folder: URL) -> (Int, [String: Int])? {
    let fm = FileManager.default
    let body = [folder.appendingPathComponent("BODY"), folder].first { d in
        ((try? fm.contentsOfDirectory(atPath: d.path)) ?? []).contains { $0.hasSuffix(".csv") && d.lastPathComponent == "BODY" } }
    guard let dir = body, let name = try? fm.contentsOfDirectory(atPath: dir.path).first(where: { $0.hasSuffix(".csv") })
    else { return nil }
    let byHeight = Dictionary(loadConfig().profiles.map { (Int(($0.height).rounded()), $0.name) }, uniquingKeysWith: { a, _ in a })
    let cols = ["time", "person", "source", "weight", "impedance", "fat_pct", "muscle_kg", "water_pct", "bone_kg", "bmr_kcal", "visceral"]
    let src = ["weight": "weight", "fat_pct": "fatRate", "muscle_kg": "muscleRate", "water_pct": "bodyWaterRate",
               "bone_kg": "boneMass", "bmr_kcal": "metabolism", "visceral": "visceralFat"]
    var lines = [cols.joined(separator: ",")], skipped: [String: Int] = [:]
    for r in readCSV(dir.appendingPathComponent(name)) {
        let hs = r["height"] ?? "", h = Int((Double(hs) ?? 0).rounded())
        guard let person = byHeight[h], let t = r["time"], t.count >= 19 else { skipped[hs, default: 0] += 1; continue }
        var row = ["time": String(t.prefix(19)).replacingOccurrences(of: " ", with: "T"), "person": person, "source": "zepp"]
        for (k, z) in src { let v = r[z] ?? ""; row[k] = v == "null" ? "" : v }
        lines.append(cols.map { row[$0] ?? "" }.joined(separator: ","))
    }
    try? (lines.joined(separator: "\n") + "\n").write(to: historyURL, atomically: true, encoding: .utf8)
    return (lines.count - 1, skipped)
}

// MARK: - PDF export

/// Renders the dashboard offscreen at iPhone width (390 pt) in its PDF layout and makes one long page,
/// so it reads like a scrolling web page on a phone.
final class PDFMaker: NSObject, WKNavigationDelegate {
    static let width: CGFloat = 390
    let web: WKWebView, win: NSWindow, done: (Data?) -> Void
    init(params: [String: Any], done: @escaping (Data?) -> Void) {
        let conf = WKWebViewConfiguration()
        let json = String(data: try! JSONSerialization.data(withJSONObject: params), encoding: .utf8)!
        conf.userContentController.addUserScript(WKUserScript(source: "window.PDF=\(json);",
                                                              injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let frame = NSRect(x: 0, y: 0, width: PDFMaker.width, height: 800)
        web = WKWebView(frame: frame, configuration: conf)
        web.appearance = NSAppearance(named: .aqua)  // always the light theme on paper
        win = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = web
        self.done = done
        super.init()
        web.navigationDelegate = self
        web.loadHTMLString(buildDashboard(), baseURL: nil)
    }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        w.evaluateJavaScript("document.documentElement.scrollHeight") { h, _ in
            let height = CGFloat((h as? NSNumber)?.doubleValue ?? 3000)
            self.win.setContentSize(NSSize(width: PDFMaker.width, height: height))
            self.web.frame = NSRect(x: 0, y: 0, width: PDFMaker.width, height: height)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let c = WKPDFConfiguration(); c.rect = NSRect(x: 0, y: 0, width: PDFMaker.width, height: height)
                w.createPDF(configuration: c) { r in self.done(try? r.get()) }
            }
        }
    }
}

// The page asks before deleting with confirm(); a web view without a UI delegate answers Cancel.
extension App: WKUIDelegate {
    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = NSAlert(); a.messageText = message
        a.addButton(withTitle: T("OK")); a.addButton(withTitle: T("Cancel"))
        guard let win = w.window else { completionHandler(a.runModal() == .alertFirstButtonReturn); return }
        a.beginSheetModal(for: win) { completionHandler($0 == .alertFirstButtonReturn) }
    }
}

extension App: UNUserNotificationCenterDelegate {
    // Without this answer macOS shows no banner while the app is in front.
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list, .sound])
    }
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        showHome()
        done()
    }
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate, CBCentralManagerDelegate, NSWindowDelegate, WKNavigationDelegate,
                 WKScriptMessageHandler {
    enum Live { case idle, active, done }
    var live = Live.idle
    var pageReady = false
    var jsQueue: [String] = []
    var central: CBCentralManager!
    let logger = Logger()
    var window: NSWindow?  // the dashboard
    var web: WKWebView?
    var homeWindow: NSWindow?  // the small one
    var openWindows = Set<NSWindow>()  // a minimized window counts as open
    var scales = loadScales()
    var guests: [String: Guest] = [:]
    lazy var notify: ((title: String, body: String)) -> Void = { [unowned self] in post($0) }
    let lastLabel = NSTextField(labelWithString: "")
    let btLabel = NSTextField(labelWithString: "")
    let remindLabel = NSTextField(labelWithString: "")
    let hintLabel = NSTextField(labelWithString: "")
    let loginBox = NSButton(checkboxWithTitle: "", target: nil, action: #selector(toggleLogin))
    let openButton = NSButton(title: "", target: nil, action: #selector(openDashboard))
    let folderButton = NSButton(title: "", target: nil, action: #selector(openFolder))
    let importButton = NSButton(title: "", target: nil, action: #selector(importZeppExport))
    let quitButton = NSButton(title: "", target: nil, action: #selector(NSApplication.terminate(_:)))
    let askLabel = NSTextField(labelWithString: "")
    let mineButton = NSButton(title: "", target: nil, action: #selector(scaleIsMine))
    let otherButton = NSButton(title: "", target: nil, action: #selector(scaleIsNotMine))
    lazy var askBox = column([askLabel, NSStackView(views: [mineButton, otherButton])], spacing: 8)

    func refreshQuestion() {
        let weighin = asked?.waiting.last
        askBox.isHidden = weighin == nil
        askLabel.stringValue = weighin.map {
            T("Not saved: {w} kg from an unknown scale. Is it yours?", ["w": kgText($0.weight)]) } ?? ""
        mineButton.title = T("It's My Scale")
        otherButton.title = T("Not Mine")
        if let homeWindow { fitToTexts(homeWindow) }
    }

    func refreshTexts() {
        openButton.title = T("Open Dashboard")
        folderButton.title = T("Open Data Folder")
        loginBox.title = T("Launch at Login")
        quitButton.title = T("Quit Scale Log")
        lastLabel.stringValue = lastLogged().map { T("Last: {s}", ["s": $0]) } ?? T("No weigh-in yet")
        importButton.title = T("Import Zepp Export…")
        hintLabel.stringValue = T("Scale Log keeps listening after you close this window.")
        switch central?.state {
        case .poweredOn?: btLabel.stringValue = T("Listening for the scale")
        case .unauthorized?: btLabel.stringValue = T("Bluetooth: not allowed (System Settings → Privacy)")
        case .poweredOff?: btLabel.stringValue = T("Bluetooth is off")
        case nil, .unknown?, .resetting?: btLabel.stringValue = T("Bluetooth: starting…")
        default: btLabel.stringValue = T("Bluetooth unavailable")
        }
        refreshQuestion()
        checkReminders()
    }

    func column(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .vertical; s.alignment = .leading; s.spacing = spacing
        return s
    }

    // NSStackView's own edgeInsets leave out the right margin when its views are aligned left.
    func padded(_ v: NSView, by m: CGFloat) -> NSView {
        let box = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(v)
        NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: m),
                                     v.topAnchor.constraint(equalTo: box.topAnchor, constant: m),
                                     box.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: m),
                                     box.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: m)])
        return box
    }

    func makeHomeWindow() -> NSWindow {
        hintLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize); hintLabel.textColor = .secondaryLabelColor
        let all = column([column([lastLabel, btLabel, remindLabel], spacing: 6), askBox,
                          column([openButton, folderButton, importButton], spacing: 8),
                          loginBox, hintLabel, quitButton], spacing: 16)
        all.setCustomSpacing(28, after: hintLabel)
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Scale Log"; w.isReleasedWhenClosed = false; w.delegate = self
        w.contentView = padded(all, by: 20)
        fitToTexts(w); w.center()
        return w
    }

    func fitToTexts(_ w: NSWindow) {
        guard let v = w.contentView else { return }
        w.setContentSize(v.fittingSize)
    }
    let body = CBUUID(string: "181B"), weightOnly = CBUUID(string: "181D")

    func scalePacket(_ ad: [String: Any]) -> Data? {
        let sd = ad[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]
        if let d = sd?[body], d.count == 13 { return d }
        if let d = sd?[weightOnly], d.count == 10 { return d }
        return nil
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        UNUserNotificationCenter.current().delegate = self
        refreshTexts()
        logger.onLog = { [weak self] row in self?.weighinLogged(row) }
        central = CBCentralManager(delegate: self, queue: .main)
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.flushStale(after: 30) }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in self?.checkReminders() }
        checkReminders()
        if !startedAtLogin() { showHome() }
    }

    func startedAtLogin() -> Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showHome()
        return true
    }

    func applicationDidBecomeActive(_ n: Notification) { updateLoginBox() }

    func weighinLogged(_ row: [String: String]) {
        refreshTexts()
        _ = buildDashboard()  // keep dashboard.html on disk current
        post(weighinNotice(row, people: !logger.cfg.profiles.isEmpty))
        showResult(row)
    }

    func post(_ notice: (title: String, body: String)) {
        let c = UNMutableNotificationContent()
        c.title = notice.title; c.body = notice.body; c.sound = .default
        // scale_time can repeat after a battery change, and a repeated identifier replaces the notification
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "weighin-" + UUID().uuidString, content: c, trigger: nil))
    }

    func showResult(_ row: [String: String]) {
        guard live != .done || row["person"] == "other" else { return }
        live = .done; liveEvent(weighinEvent(row, people: !logger.cfg.profiles.isEmpty))
    }

    func lastLogged() -> String? {
        guard let last = readCSV(logURL).last(where: { $0["person"] != DELETED }) else { return nil }
        let title = weighinNotice(last, people: !loadConfig().profiles.isEmpty).title
        return "\(title) · \(localTime(last["scale_time"] ?? ""))"
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn {
            c.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        }
        refreshTexts()
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData ad: [String: Any], rssi: NSNumber) {
        if let d = scalePacket(ad) { receive(d, from: p.identifier.uuidString) }
    }

    /// The logger for a scale's packets, nil for a scale to ignore. No id: a replayed packet of the user's scale.
    func logger(for id: String?) -> Logger? {
        guard let id, !scales.mine.contains(id) else { return logger }
        guard !scales.other.contains(id) else { return nil }
        let guest = guests[id] ?? Guest(id: id) { [unowned self] in weighinWaits($0) }
        guests[id] = guest
        return guest
    }

    func receive(_ d: Data, from id: String?) {
        guard let log = logger(for: id), d != log.lastPacket else { return }
        log.lastPacket = d
        guard let r = decode(d) else { return }
        let isLive = log === logger || scales.mine.isEmpty  // asked first: handle() can adopt the scale
        log.handle(r)          // may log the weigh-in -> onLog -> "done"
        if isLive { moveLive(r) }
    }

    func flushStale(after seconds: TimeInterval) {
        for guest in guests.values { guest.flushStale(after: seconds) }
        logger.flushStale(after: seconds)
    }

    func weighinWaits(_ guest: Guest) {
        if scales.mine.isEmpty { adopt(guest) } else { notify(unknownScaleNotice(guest.waiting.last!)) }
        refreshQuestion()
    }

    /// The first scale and the answer "It's My Scale" go the same way. A weigh-in that the csv did not take
    /// keeps waiting, and the scale stays unknown, so the question stays too.
    func adopt(_ guest: Guest) {
        guest.waiting = guest.waiting.filter { !logger.write($0) }
        guard guest.waiting.isEmpty else { return }
        logger.pending.merge(guest.pending) { mine, _ in mine }
        guest.pending = [:]
        logger.lastPacket = guest.lastPacket  // its next repeat is no news
        scales.mine.append(guest.id); saveScales(scales)
        guests[guest.id] = nil
    }

    /// The scale that the question in the small window is about.
    var asked: Guest? { guests.values.filter { !$0.waiting.isEmpty }.max { $0.lastWait < $1.lastWait } }

    @objc func scaleIsMine() { if let asked { answer(asked, mine: true) } }
    @objc func scaleIsNotMine() { if let asked { answer(asked, mine: false) } }

    func answer(_ guest: Guest, mine: Bool) {
        if mine {
            let before = live
            adopt(guest)
            live = before  // these weigh-ins are over, they must not hold up the next one on the live screen
            if web != nil { loadPage() }  // the page expects weigh-ins in order of time
        } else {
            scales.other.append(guest.id); saveScales(scales)
            guests[guest.id] = nil
        }
        refreshQuestion()
    }

    func moveLive(_ r: Reading) {
        guard r.kg else { return }
        let onScale = r.weight >= 10 && !r.removed
        switch (live, onScale) {
        case (.idle, true), (.active, true),
             (.done, true) where r.weightOnly && !r.stabilized:  // the stepped-off packet was lost
            live = .active
            liveEvent(["phase": r.phase, "weight": r.weight,
                       "person": personGuess(r.weight) ?? NSNull()])
        case (.active, false):
            live = .idle
            liveEvent(["phase": "off", "saved": r.weightOnly && r.stabilized])
        case (.done, false):
            live = .idle       // stepped off after results: ready for the next person
        default: break
        }
    }

    func personGuess(_ w: Double) -> String? {
        let c = loadConfig()
        guard let p = c.profiles.min(by: { abs($0.last_weight - w) < abs($1.last_weight - w) }),
              abs(p.last_weight - w) <= c.match_kg else { return nil }
        return p.name
    }

    /// Send a live weigh-in event to the page, if the dashboard is open.
    func liveEvent(_ ev: [String: Any]) {
        guard let window, openWindows.contains(window) else { return }
        let json = String(data: try! JSONSerialization.data(withJSONObject: ev), encoding: .utf8)!
        js("window.scaleLive && scaleLive(\(json))")
    }

    func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let body = m.body as? [String: Any] else { return }
        if body["action"] as? String == "exportPDF" { exportPDF(body); return }
        pageEdited(body)
        refreshTexts()
    }

    /// Removing the last person makes the open page show every weigh-in, also those it was built without: load it again.
    func pageEdited(_ m: [String: Any]) {
        applyPageMessage(m)
        let action = m["action"] as? String
        if ["setPerson", "deletePerson"].contains(action) { logger.cfg = loadConfig() }
        if action == "deletePerson" && logger.cfg.profiles.isEmpty { loadPage() } else { _ = buildDashboard() }
    }

    func loadPage() {
        let html = buildDashboard()
        pageReady = false
        web?.loadHTMLString(html, baseURL: nil)
    }

    var pdfMaker: PDFMaker?

    @objc func importZeppExport() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.message = T("Choose the unzipped Zepp export folder (the one that contains a BODY folder).")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let a = NSAlert()
        if let (n, skipped) = importZepp(url) {
            refreshTexts()
            a.messageText = T("Imported {n} weigh-ins from Zepp", ["n": String(n)])
            if !skipped.isEmpty {
                let list = skipped.sorted { $0.value > $1.value }.map { "\($0.key) cm: \($0.value)" }.joined(separator: ", ")
                a.informativeText = T("Skipped weigh-ins whose height matches no person ({list}). Zepp tags each weigh-in with its member's height: add a person with that height and import again.", ["list": list])
            }
            if window?.isVisible == true { openDashboard() }
        } else {
            a.messageText = T("No Zepp body data found")
            a.informativeText = T("Choose the folder that contains a BODY folder with a .csv file.")
        }
        a.runModal()
    }

    func exportPDF(_ m: [String: Any]) {
        guard pdfMaker == nil else { return }
        let person = m["person"] as? String ?? "me"
        let params: [String: Any] = ["person": person, "range": m["range"] ?? "1Y", "when": m["when"] ?? "any", "lang": m["lang"] ?? "en"]
        js("toast(Tr('PDF…'))")
        pdfMaker = PDFMaker(params: params) { [weak self] data in
            guard let self else { return }
            pdfMaker = nil
            guard let data, let win = window else { js("toast('PDF failed')"); return }
            let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd"
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue = "Scale Log \(person == "me" ? "" : person + " ")\(day.string(from: Date())).pdf"
            panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            panel.beginSheetModal(for: win) { resp in
                guard resp == .OK, let url = panel.url else { return }
                do { try data.write(to: url); NSWorkspace.shared.activateFileViewerSelecting([url]) }
                catch { NSAlert(error: error).runModal() }
            }
        }
    }

    /// Overdue text in the small window + one notification per person per day when a weigh-in is overdue.
    func checkReminders() {
        let due = overduePeople()
        remindLabel.isHidden = due.isEmpty
        remindLabel.stringValue = due.map { T("{name}: no weigh-in for {n} days", ["name": $0.0 == "me" ? T("You") : $0.0, "n": String($0.1)]) }
            .joined(separator: "\n")
        if let homeWindow { fitToTexts(homeWindow) }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: loadConfig().time_zone ?? defaultTZ)
        let today = f.string(from: Date())
        for (name, days) in due where UserDefaults.standard.string(forKey: "notified-" + name) != today {
            UserDefaults.standard.set(today, forKey: "notified-" + name)
            let c = UNMutableNotificationContent()
            c.title = name == "me" ? T("Time to weigh in") : T("Time for {name} to weigh in", ["name": name])
            c.body = T("It’s been {n} days since the last weigh-in.", ["n": String(days)])
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "remind-" + name, content: c, trigger: nil))
        }
    }

    func js(_ code: String) {
        if pageReady { web?.evaluateJavaScript(code) } else { jsQueue.append(code) }
    }

    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        pageReady = true
        let q = jsQueue; jsQueue = []
        for c in q { w.evaluateJavaScript(c) }
    }

    @objc func openDashboard() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 860),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Scale Log"; w.isReleasedWhenClosed = false; w.delegate = self
            w.setFrameAutosaveName("ScaleLogDashboard")
            let conf = WKWebViewConfiguration(); conf.userContentController.add(self, name: "scalelog")
            let v = WKWebView(frame: w.contentView!.bounds, configuration: conf); v.autoresizingMask = [.width, .height]
            v.setValue(false, forKey: "drawsBackground")
            v.navigationDelegate = self; v.uiDelegate = self
            w.contentView = v; window = w; web = v
            if w.frame.origin == .zero { w.center() }
        }
        loadPage()
        show(window!)
    }

    func showHome() {
        updateLoginBox()  // it can be changed in System Settings
        let w = homeWindow ?? makeHomeWindow()
        homeWindow = w
        show(w)
    }

    func show(_ w: NSWindow) {
        openWindows.insert(w)
        NSApp.setActivationPolicy(.regular)  // show in Dock / Cmd-Tab while a window is open
        w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ n: Notification) {
        if let w = n.object as? NSWindow { openWindows.remove(w) }
        if openWindows.isEmpty { NSApp.setActivationPolicy(.accessory) }
    }

    @objc func openFolder() { NSWorkspace.shared.open(dataDir) }

    @objc func toggleLogin() {
        let s = SMAppService.mainApp
        do { if s.status == .enabled { try s.unregister() } else { try s.register() } }
        catch { NSAlert(error: error).runModal() }
        updateLoginBox()
    }
    func updateLoginBox() { loginBox.state = SMAppService.mainApp.status == .enabled ? .on : .off }
}

func bytes(_ hex: String) -> Data {
    var d = Data(), s = Substring(hex)
    while s.count >= 2 { d.append(UInt8(s.prefix(2), radix: 16)!); s = s.dropFirst(2) }
    return d
}

/// "<hex>" is a packet of the user's scale, "<id> <hex>" one of scale <id>, "mine <id>" and "other <id>" are the answers.
func replay(_ line: Substring, in a: App) {
    let words = line.split(separator: " ").map(String.init)
    switch words[0] {
    case "mine", "other": if let guest = a.guests[words[1]] { a.answer(guest, mine: words[0] == "mine") }
    default: a.receive(bytes(words.last!), from: words.count > 1 ? words[0] : nil)
    }
}

func printReplay(_ a: App) {
    for call in a.jsQueue { print("event", call, separator: "\t") }
    a.jsQueue = []
    if !a.askLabel.stringValue.isEmpty { print("question", a.askLabel.stringValue, separator: "\t") }
}

// Test mode: ScaleLog --replay packets.txt  (a line per packet or answer, see replay(); use with SCALELOG_DIR)
if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--replay" {
    let a = App(), lg = a.logger, w = NSWindow()  // stands for the open dashboard, never put on screen
    a.window = w; a.openWindows.insert(w)
    a.notify = { print("notice", $0.title, $0.body, separator: "\t") }
    lg.onLog = { row in
        a.notify(weighinNotice(row, people: !lg.cfg.profiles.isEmpty))
        a.showResult(row)
    }
    for line in (try! String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)).split(separator: "\n") {
        replay(line, in: a)
        printReplay(a)
    }
    a.flushStale(after: -1)
    printReplay(a)
    exit(0)
}

// Test mode: ScaleLog --apply '{"action":...}'  (applies one page message and writes dashboard.html; use with SCALELOG_DIR)
if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--apply" {
    let a = App(); a.pageReady = true
    a.pageEdited(try! JSONSerialization.jsonObject(with: Data(CommandLine.arguments[2].utf8)) as! [String: Any])
    print(overduePeople())
    if !a.pageReady { print("page loads again") }
    exit(0)
}

// Test mode: ScaleLog --import-zepp FOLDER  (imports a Zepp export into history.csv; use with SCALELOG_DIR)
if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--import-zepp" {
    print(importZepp(URL(fileURLWithPath: CommandLine.arguments[2])).map { "imported \($0.0), skipped \($0.1)" } ?? "no BODY csv")
    exit(0)
}

// Test mode: ScaleLog --pdf out.pdf PERSON LANG   (writes the phone-width PDF and quits)
var testPDF: PDFMaker?
if CommandLine.arguments.count == 5 && CommandLine.arguments[1] == "--pdf" {
    let a = CommandLine.arguments
    _ = NSApplication.shared
    testPDF = PDFMaker(params: ["person": a[3], "range": "1Y", "when": "any", "lang": a[4]]) { d in
        if let d { try? d.write(to: URL(fileURLWithPath: a[2])); print("wrote", d.count, "bytes") } else { print("failed") }
        exit(d == nil ? 1 : 0)
    }
    NSApplication.shared.run()
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
