import AppKit
import SwiftUI

// MARK: - Smart names

extension SelfTest {
    static func smartNameChecks(outDir: URL) async {
        Prefs.registerDefaults()
        let dir = outDir.appendingPathComponent("smart-names")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let settings = SmartNameSettings(enabled: true, engine: .onDevice, keepDate: true)
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        let stamp = CaptureFiles.stamp(date)

        func writePNG(_ image: CGImage?, _ name: String, in folder: URL? = nil) throws -> URL {
            guard let image else { throw ConversionError("couldn't draw \(name)") }
            let url = (folder ?? dir).appendingPathComponent(name)
            try ImageConverter.data(from: image, type: .png).write(to: url)
            return url
        }
        func expect(_ got: String?, _ want: String?, _ what: String) throws {
            guard got == want else { throw ConversionError("\(what): got \(got.map { "“\($0)”" } ?? "nil"), want \(want.map { "“\($0)”" } ?? "nil")") }
        }

        print("      Apple Intelligence: \(AppleIntelligence.isBuiltIn ? "built in" : "not built in (older SDK)"), status \(AppleIntelligence.status)")

        await check("Smart names: file names are safe everywhere") {
            try expect(SmartNamer.safe("Invoice: 4821 / Q4\n<draft>?", maxBytes: 150), "Invoice - 4821 - Q4 draft", "punctuation")
            try expect(SmartNamer.safe("Standup 10:30 a:b|c", maxBytes: 150), "Standup 10.30 a-b-c", "colons")
            try expect(SmartNamer.safe("Family 👨\u{200D}👩\u{200D}👧 photo\u{202E}gnp.exe", maxBytes: 150),
                       "Family 👨\u{200D}👩\u{200D}👧 photognp.exe", "joiners kept, overrides removed")
            try expect(SmartNamer.safe("..hidden", maxBytes: 150), "hidden", "leading dots")
            try expect(SmartNamer.safe("会議メモ 📅 2027", maxBytes: 150), "会議メモ 📅 2027", "other scripts")
            try expect(SmartNamer.safe("a\u{200B}b\u{202E}c", maxBytes: 150), "abc", "invisible characters")
            let long = SmartNamer.safe(String(repeating: "é", count: 200), maxBytes: 150)
            guard long.utf8.count <= 150, !long.isEmpty else { throw ConversionError("long name is \(long.utf8.count) bytes") }
            return []
        }

        await check("Smart names: window titles lose the app's name, counts and e-mail addresses") {
            try expect(SmartNamer.cleanTitle("(3) Inbox - me@example.com - Gmail", app: "Google Chrome"), "Inbox - Gmail", "Gmail")
            try expect(SmartNamer.cleanTitle("SmartNames.swift — Edited", app: "TextEdit"), "SmartNames.swift", "edited")
            try expect(SmartNamer.cleanTitle("Planner", app: "Planner"), nil, "the app's own name")
            try expect(SmartNamer.cleanTitle("Untitled", app: "TextEdit"), nil, "untitled")
            try expect(SmartNamer.cleanTitle("Budget 2027 – Google Sheets - Google Chrome", app: "Google Chrome"),
                       "Budget 2027 - Google Sheets", "browser suffix")
            try expect(SmartNamer.cleanTitle("/Users/me/Projects/Spinform/README.md", app: "Xcode"), "README.md", "path")
            return []
        }

        await check("Smart names: model replies become titles, apologies don't") {
            try expect(SmartNamer.cleanModelTitle("Title: \"Stripe invoice 4821.\"", app: "Safari"), "Stripe invoice 4821", "quotes")
            try expect(SmartNamer.cleanModelTitle("\n\nQuarterly plan in Notes\nThis screenshot shows…", app: "Notes"),
                       "Quarterly plan", "first line, app dropped")
            try expect(SmartNamer.cleanModelTitle("I'm sorry, but I can't help with that.", app: nil), nil, "refusal")
            try expect(SmartNamer.cleanModelTitle("Team offsite photo.png", app: nil), "Team offsite photo", "extension")
            return []
        }

        let screenshot = SampleArt.fakeScreenshot()
        await check("Smart names: a screenshot is named by its biggest text") {
            guard let screenshot else { throw ConversionError("no sample screenshot") }
            let analysis = await Task.detached { SmartNamer.analyze(screenshot, source: .none) }.value
            let heading = SmartNamer.headline(analysis.lines)
            guard heading?.lowercased() == "quarterly plan" else {
                throw ConversionError("headline \(heading ?? "nil"); lines: \(analysis.lines.prefix(8).map(\.text))")
            }
            let planner = CaptureSource(app: "Planner", windowTitle: "Planner", fill: 1, share: 1)
            guard let name = await SmartNamer.name(screenshot, source: planner, settings: settings) else {
                throw ConversionError("no name")
            }
            let base = SmartNamer.fileBase(name, date: date, keepDate: true)
            guard base.lowercased() == "quarterly plan (planner) \(stamp)" || name.engine == "Apple Intelligence" else {
                throw ConversionError("named “\(base)” by \(name.engine)")
            }
            guard name.text.contains("Launch Spinform"), name.keywords.contains(where: { $0.lowercased() == "quarterly" }) else {
                throw ConversionError("text or keywords missing: \(name.keywords)")
            }
            print("      → \(base) (\(name.engine)); keywords \(name.keywords.prefix(6).joined(separator: ", "))")
            return []
        }

        await check("Smart names: a window capture leads with the window's title") {
            guard let screenshot else { throw ConversionError("no sample screenshot") }
            var analysis = await Task.detached { SmartNamer.analyze(screenshot, source: .none) }.value
            analysis.source = CaptureSource(app: "Safari", windowTitle: "Invoice 4821 – Stripe", fill: 1, share: 1)
            let title = SmartNamer.localTitle(analysis) ?? ""
            guard title.hasPrefix("Invoice 4821 - Stripe") else { throw ConversionError("“\(title)”") }
            // A small area of a big window: what's in the area comes first.
            analysis.source = CaptureSource(app: "Safari", windowTitle: "Invoice 4821 – Stripe", fill: 1, share: 0.1)
            let part = SmartNamer.localTitle(analysis) ?? ""
            guard part.lowercased().hasPrefix("quarterly plan"), part.contains("Invoice 4821") else { throw ConversionError("area: “\(part)”") }
            print("      → window “\(title)”, area “\(part)”")
            return []
        }

        await check("Smart names: the window under a capture is found, front to back") {
            let back = CaptureSourceFinder.Window(id: 1, app: "Finder", title: "Downloads", bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
            let front = CaptureSourceFinder.Window(id: 2, app: "Safari", title: "Invoice 4821", bounds: CGRect(x: 100, y: 100, width: 400, height: 300))
            let inside = CaptureSourceFinder.source(forCGRect: CGRect(x: 150, y: 150, width: 200, height: 100), in: [front, back])
            guard inside.app == "Safari", inside.fill > 0.99, inside.share < 0.3 else { throw ConversionError("inside: \(inside)") }
            let whole = CaptureSourceFinder.source(forCGRect: CGRect(x: 100, y: 100, width: 400, height: 300), in: [front, back])
            guard whole.app == "Safari", whole.share > 0.99 else { throw ConversionError("window: \(whole)") }
            let screen = CaptureSourceFinder.source(forCGRect: CGRect(x: 0, y: 0, width: 1000, height: 800), in: [front, back])
            guard screen.app == "Finder", screen.fill > 0.7 else { throw ConversionError("screen: \(screen)") }
            return []
        }

        await check("Smart names: a photo without text still gets a name or keeps its own") {
            guard let photo = SampleArt.subjectPhoto(width: 640, height: 480) else { throw ConversionError("no photo") }
            let labels = await Task.detached { SmartNamer.labels(in: photo) }.value
            let name = await SmartNamer.name(photo, source: .none, settings: settings)
            print("      labels \(labels); name \(name?.title ?? "none (keeps the date name)")")
            if let name, name.title.isEmpty { throw ConversionError("empty title") }
            return []
        }

        await check("Smart names: Claude requests and replies have the right shape") {
            let body = ClaudeNamer.body(imageBase64: "AAAA", context: "App: Safari\n\nName:", model: "claude-opus-5-6")
            let data = try JSONSerialization.data(withJSONObject: body)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["model"] as? String == "claude-opus-5-6", json["fallbacks"] as? String == "default",
                  let output = json["output_config"] as? [String: Any], output["effort"] as? String == "low",
                  let format = output["format"] as? [String: Any], format["type"] as? String == "json_schema",
                  let messages = json["messages"] as? [[String: Any]], let content = messages.first?["content"] as? [[String: Any]],
                  content.first?["type"] as? String == "image" else {
                throw ConversionError("body: \(String(decoding: data, as: UTF8.self).prefix(300))")
            }
            guard ClaudeNamer.body(imageBase64: "A", context: "", model: "claude-haiku-5-5")["fallbacks"] == nil else {
                throw ConversionError("Haiku has no fallbacks")
            }
            let request = ClaudeNamer.makeRequest(path: "/v1/messages", key: "k", model: "claude-opus-5-6")
            guard request.value(forHTTPHeaderField: "anthropic-version") == ClaudeNamer.apiVersion,
                  request.value(forHTTPHeaderField: "anthropic-beta") == "server-side-fallback-2026-07-01" else {
                throw ConversionError("headers \(request.allHTTPHeaderFields ?? [:])")
            }
            let reply = """
                {"stop_reason":"end_turn","content":[{"type":"thinking","thinking":""},\
                {"type":"text","text":"{\\"title\\":\\"Stripe invoice 4821\\",\\"keywords\\":[\\"billing\\"]}"}]}
                """
            let parsed = try ClaudeNamer.parse(Data(reply.utf8))
            guard parsed.title == "Stripe invoice 4821", parsed.keywords == ["billing"] else { throw ConversionError("parsed \(parsed)") }
            let refused = #"{"stop_reason":"refusal","content":[]}"#
            if (try? ClaudeNamer.parse(Data(refused.utf8))) != nil { throw ConversionError("a refusal was read as a name") }
            guard let jpeg = ClaudeNamer.jpegData(screenshot ?? SampleArt.solid(0x123456, width: 3000, height: 2000)!, maxSide: 1568),
                  let small = NSImage(data: jpeg), max(small.size.width, small.size.height) <= 1568 else {
                throw ConversionError("picture not made smaller")
            }
            return []
        }

        await check("Smart names: a saved capture is renamed and tagged for Spotlight") {
            let names = SmartNames.shared
            let file = try writePNG(screenshot, "\(CaptureFiles.baseName(date: date)).png")
            guard let image = screenshot else { throw ConversionError("no screenshot") }
            let planner = CaptureSource(app: "Planner", windowTitle: "Planner", fill: 1, share: 1)
            var final: URL?
            names.start(image: image, file: file, savedToFolder: true, historyID: nil, source: planner, date: date,
                        settings: settings) { final = $0 }
            guard names.isNaming(file) else { throw ConversionError("not naming") }
            await names.waitForAll()
            let renamed = names.resolve(file)
            guard let final, final == renamed, renamed != file, FileManager.default.fileExists(atPath: renamed.path),
                  !FileManager.default.fileExists(atPath: file.path) else {
                throw ConversionError("not renamed: \(names.resolve(file).lastPathComponent)")
            }
            guard renamed.pathExtension == "png", renamed.lastPathComponent.hasSuffix("\(stamp).png") else {
                throw ConversionError("name \(renamed.lastPathComponent)")
            }
            let comment = SmartNamer.plistAttribute(renamed, "com.apple.metadata:kMDItemFinderComment") as? String ?? ""
            let keywords = SmartNamer.plistAttribute(renamed, "com.apple.metadata:kMDItemKeywords") as? [String] ?? []
            guard comment.contains("Launch Spinform"), !keywords.isEmpty else {
                throw ConversionError("Spotlight tags: “\(comment.prefix(80))”, \(keywords)")
            }
            print("      → \(renamed.lastPathComponent)")
            return [renamed]
        }

        await check("Smart names: an editor waits for the name; a dragged file keeps its name") {
            let names = SmartNames.shared
            defer { names.namer = nil }
            guard let image = SampleArt.solid(0x8B5CF6, width: 200, height: 120) else { throw ConversionError("art") }
            names.namer = { _, _, _ in
                try? await Task.sleep(nanoseconds: 500_000_000)
                return SmartName(title: "Slow name", app: "Notes", keywords: [], text: "", engine: "test")
            }
            let waited = try writePNG(image, "\(CaptureFiles.baseName(date: date.addingTimeInterval(1))).png")
            names.start(image: image, file: waited, savedToFolder: true, historyID: nil, source: .none, date: date, settings: settings)
            let opened = await names.settled(waited, wait: 4)
            guard opened.lastPathComponent == "Slow name (Notes) \(stamp).png", FileManager.default.fileExists(atPath: opened.path) else {
                throw ConversionError("editor got \(opened.lastPathComponent)")
            }
            let dragged = try writePNG(image, "\(CaptureFiles.baseName(date: date.addingTimeInterval(2))).png")
            names.start(image: image, file: dragged, savedToFolder: true, historyID: nil, source: .none, date: date, settings: settings)
            guard names.hold(dragged) == dragged else { throw ConversionError("hold moved it") }
            await names.waitForAll()
            guard names.resolve(dragged) == dragged, FileManager.default.fileExists(atPath: dragged.path),
                  names.name(for: dragged)?.title == "Slow name" else {
                throw ConversionError("dragged file was renamed to \(names.resolve(dragged).lastPathComponent)")
            }
            // Too slow: the editor opens the file as it is, and it isn't renamed under it afterwards.
            names.namer = { _, _, _ in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                return SmartName(title: "Very slow name", app: nil, keywords: [], text: "", engine: "test")
            }
            let slow = try writePNG(image, "\(CaptureFiles.baseName(date: date.addingTimeInterval(3))).png")
            names.start(image: image, file: slow, savedToFolder: true, historyID: nil, source: .none, date: date, settings: settings)
            let early = await names.settled(slow, wait: 0.2)
            await names.waitForAll()
            guard early == slow, FileManager.default.fileExists(atPath: slow.path) else {
                throw ConversionError("slow file moved to \(names.resolve(slow).lastPathComponent)")
            }
            // Off in Settings: nothing happens.
            let off = SmartNameSettings(enabled: false)
            guard !names.start(image: image, file: slow, savedToFolder: true, historyID: nil, source: .none, settings: off) else {
                throw ConversionError("named while off")
            }
            return []
        }

        await check("Smart names: Capture History finds captures by their name and text") {
            let store = dir.appendingPathComponent("history")
            let history = CaptureHistory(directory: store)
            let file = try writePNG(SampleArt.solid(0x22C55E, width: 40, height: 30), "history-shot.png")
            let item = try history.add(file: file, kind: .screenshot, width: 40, height: 30)
            history.describe(item.id, name: SmartName(title: "Quarterly plan", app: "Planner", keywords: [],
                                                      text: "Launch Spinform to friends and family", engine: "test"))
            guard let saved = history.items.first, saved.matches("friends"), saved.matches("PLANNER quarterly"),
                  saved.matches("  "), !saved.matches("invoice") else { throw ConversionError("search") }
            let reopened = CaptureHistory(directory: store)
            guard reopened.items.first?.title == "Quarterly plan", reopened.items.first?.app == "Planner" else {
                throw ConversionError("the name wasn't kept")
            }
            // A history saved by an older Spinform (no names) still opens.
            let old = dir.appendingPathComponent("old-history")
            try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: file, to: old.appendingPathComponent("x.png"))
            let json = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","date":700000000,"kind":"screenshot","fileName":"x.png","width":40,"height":30}]"#
            try Data(json.utf8).write(to: old.appendingPathComponent("history.json"))
            let legacy = CaptureHistory(directory: old)
            guard legacy.items.count == 1, legacy.items[0].title == nil else { throw ConversionError("old history: \(legacy.items.count) items") }
            // Putting a capture back uses its name.
            let restored = try reopened.restore(reopened.items[0], to: dir.appendingPathComponent("restored"))
            guard restored.lastPathComponent.hasPrefix("Quarterly plan (Planner) ") else {
                throw ConversionError("restored as \(restored.lastPathComponent)")
            }
            return [restored]
        }

        await check("Smart names: new macOS screenshots in the watched folder are named, other files aren't") {
            let folder = dir.appendingPathComponent("system-shots")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let watcher = SystemScreenshotWatcher()
            watcher.settingsOverride = settings
            var named: [URL] = []
            watcher.onNamed = { named.append($0) }
            watcher.watch(folder)
            defer { watcher.stop() }
            // A picture that isn't a screenshot.
            let photo = try writePNG(SampleArt.solid(0xF97316, width: 300, height: 200), "photo.png", in: folder)
            // macOS writes a hidden file, marks it, then gives it its name.
            let hidden = try writePNG(screenshot, ".Screenshot 2026-12-22 at 10.00.00.png", in: folder)
            SmartNamer.setPlistAttribute(hidden, "com.apple.metadata:kMDItemIsScreenCapture", true)
            SmartNamer.setPlistAttribute(hidden, "com.apple.metadata:kMDItemScreenCaptureType", "selection")
            let shot = folder.appendingPathComponent("Screenshot 2026-12-22 at 10.00.00.png")
            try FileManager.default.moveItem(at: hidden, to: shot)
            guard await waitUntil(20, { !named.isEmpty }) else { throw ConversionError("nothing was named") }
            guard let result = named.first, result.lastPathComponent.lowercased().hasPrefix("quarterly plan"),
                  !FileManager.default.fileExists(atPath: shot.path) else {
                throw ConversionError("named \(named.map(\.lastPathComponent))")
            }
            guard FileManager.default.fileExists(atPath: photo.path), named.count == 1 else {
                throw ConversionError("a picture that isn't a screenshot was renamed")
            }
            print("      → \(result.lastPathComponent)")
            return [result]
        }

        await check("Smart names: existing pictures can be named in one go") {
            let folder = dir.appendingPathComponent("batch")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let one = try writePNG(screenshot, "Screenshot 1.png", in: folder)
            let blank = try writePNG(SampleArt.solid(0xFFFFFF, width: 120, height: 90), "Screenshot 2.png", in: folder)
            let results = await ScreenshotRenamer.rename([one, blank], settings: settings, quiet: true)
            guard results.count == 2, results[0].lastPathComponent.lowercased().hasPrefix("quarterly plan"),
                  FileManager.default.fileExists(atPath: results[1].path) else {
                throw ConversionError("results \(results.map(\.lastPathComponent))")
            }
            return results
        }
    }
}

// MARK: - Window pictures

extension Snapshots {
    static func smartNameShots(suffix: String, output: URL, art: URL) async {
        await shoot("settings-smart-names-\(suffix)", output, size: CGSize(width: 520, height: 470), wait: 1.5) {
            Form { SmartNamesSection(statusOverride: .ready) }
                .formStyle(.grouped)
                .tint(Theme.accent)
        }

        // A card whose capture has just been named.
        let names = SmartNames.shared
        let screenshotURL = art.appendingPathComponent("smart-card.png")
        if let image = SampleArt.fakeScreenshot(), let data = try? ImageConverter.data(from: image, type: .png) {
            try? data.write(to: screenshotURL)
            names.namer = { _, _, _ in
                SmartName(title: "Quarterly plan", app: "Planner", keywords: [], text: "", engine: "test")
            }
            names.start(image: image, file: screenshotURL, savedToFolder: false, historyID: nil, source: .none,
                        settings: SmartNameSettings(enabled: true))
            await names.waitForAll()
            names.namer = nil
            let result = CaptureResult(url: screenshotURL, kind: .screenshot, savedToFolder: true,
                                       pixelSize: CGSize(width: image.width, height: image.height))
            await shoot("capture-overlay-named-\(suffix)", output, size: QuickAccess.cardSize, wait: 2, clear: true) {
                QuickAccessCard(result: result, actions: QuickActions(), forceHover: false)
            }
        }

        // The history, searched.
        let store = art.appendingPathComponent("smart-history-\(suffix)")
        try? FileManager.default.removeItem(at: store)
        let history = CaptureHistory(directory: store)
        let samples: [(String, String, String, UInt32)] = [
            ("Quarterly plan", "Planner", "Launch Spinform to friends and family", 0x8B5CF6),
            ("Invoice 4821 - Stripe", "Safari", "Invoice 4821 paid", 0x22C55E),
            ("Flight to Mumbai - boarding pass", "Mail", "Boarding pass seat 14A", 0x0EA5E9),
            ("Plan B for the launch", "Notes", "Plan B", 0xF97316),
        ]
        for (index, sample) in samples.enumerated() {
            let file = art.appendingPathComponent("smart-\(index).png")
            if let image = SampleArt.solid(sample.3, width: 320, height: 200), let data = try? ImageConverter.data(from: image, type: .png) {
                try? data.write(to: file)
            }
            if let item = try? history.add(file: file, kind: .screenshot, width: 1440, height: 900,
                                           date: Date().addingTimeInterval(-Double(index) * 2400)) {
                history.describe(item.id, name: SmartName(title: sample.0, app: sample.1, keywords: [], text: sample.2, engine: "test"))
            }
        }
        await shoot("history-search-\(suffix)", output, size: CGSize(width: 860, height: 560), wait: 2.5) {
            HistoryView(history: history, query: "plan")
        }
    }
}
