import AppKit
import ImageIO
import Security
import UniformTypeIdentifiers
import Vision
#if canImport(FoundationModels)
import FoundationModels
#endif

// Smart names: each screenshot is read (its text, the window it came from, what's in the picture)
// and saved under a name that says what it shows, like "Invoice 4821 (Safari) 2026-12-22 at 12.14.05.png",
// so Finder and Spotlight can find it later. Everything runs on this Mac unless Claude is chosen in Settings.

// MARK: - Settings

extension Prefs {
    static let smartNames = "smartNamesEnabled"
    static let smartNamesEngine = "smartNamesEngine"
    static let smartNamesKeepDate = "smartNamesKeepDate"
    static let smartNamesSystemShots = "smartNamesSystemScreenshots"
    static let smartNamesClaudeModel = "smartNamesClaudeModel"

    static func registerSmartNameDefaults() {
        UserDefaults.standard.register(defaults: [
            smartNames: true,
            smartNamesEngine: SmartNameEngine.onDevice.rawValue,
            smartNamesKeepDate: true,
            smartNamesSystemShots: false,
            smartNamesClaudeModel: ClaudeNamer.defaultModel,
        ])
    }
}

/// Who writes the names.
enum SmartNameEngine: String, CaseIterable, Identifiable {
    /// Apple Intelligence when it's on, otherwise the screen's text and the window's title. Nothing leaves the Mac.
    case onDevice
    /// Claude looks at the picture itself (it's sent to Anthropic). Falls back to this Mac when it can't be reached.
    case claude

    var id: String { rawValue }

    var label: String {
        switch self {
        case .onDevice: "On this Mac (private)"
        case .claude: "Claude (sends the picture to Anthropic)"
        }
    }
}

struct SmartNameSettings: Sendable {
    var enabled = true
    var engine: SmartNameEngine = .onDevice
    var keepDate = true
    var claudeModel = ClaudeNamer.defaultModel
    var claudeKey: String?

    @MainActor static var current: SmartNameSettings {
        let defaults = UserDefaults.standard
        var settings = SmartNameSettings()
        settings.enabled = defaults.bool(forKey: Prefs.smartNames)
        settings.engine = SmartNameEngine(rawValue: defaults.string(forKey: Prefs.smartNamesEngine) ?? "") ?? .onDevice
        settings.keepDate = defaults.bool(forKey: Prefs.smartNamesKeepDate)
        settings.claudeModel = defaults.string(forKey: Prefs.smartNamesClaudeModel) ?? ClaudeNamer.defaultModel
        // The key is only read when it's needed, so people who never use Claude never see a keychain question.
        if settings.engine == .claude { settings.claudeKey = ClaudeKey.value }
        return settings
    }
}

// MARK: - Where a capture came from

/// The app and window a capture shows.
struct CaptureSource: Sendable, Equatable {
    var app: String?
    var windowTitle: String?
    /// How much of the capture that window fills (0…1).
    var fill: Double = 0
    /// How much of that window is in the capture (0…1); near 1 when the capture is the window.
    var share: Double = 0

    static let none = CaptureSource()
}

enum CaptureSourceFinder {
    struct Window: Sendable, Equatable {
        let id: CGWindowID
        let app: String
        let title: String
        /// Global CoreGraphics coordinates (top-left origin).
        let bounds: CGRect
    }

    /// Ordinary app windows on screen, front to back (not Spinform's own).
    @MainActor
    static func windows() -> [Window] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        return list.compactMap { info -> Window? in
            guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != me,
                  let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary),
                  bounds.width >= 40, bounds.height >= 40 else { return nil }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            guard alpha > 0.05 else { return nil }
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            let app = NSRunningApplication(processIdentifier: pid)?.localizedName ?? owner
            return Window(id: number, app: app, title: info[kCGWindowName as String] as? String ?? "", bounds: bounds)
        }
    }

    /// The window that fills most of `rect` (global AppKit points, bottom-left origin).
    @MainActor
    static func source(for rect: CGRect) -> CaptureSource {
        source(forCGRect: ScreenGrabber.cgRect(rect, primaryHeight: ScreenGrabber.primaryHeight), in: windows())
    }

    /// A captured window.
    @MainActor
    static func source(forWindow id: CGWindowID) -> CaptureSource {
        guard let window = windows().first(where: { $0.id == id }) else { return .none }
        return CaptureSource(app: window.app.isEmpty ? nil : window.app, windowTitle: window.title.isEmpty ? nil : window.title,
                             fill: 1, share: 1)
    }

    /// Samples a grid over the capture; each point belongs to the frontmost window under it.
    static func source(forCGRect rect: CGRect, in windows: [Window]) -> CaptureSource {
        guard rect.width >= 1, rect.height >= 1, !windows.isEmpty else { return .none }
        let steps = 14
        var hits: [CGWindowID: Int] = [:]
        for i in 0..<steps {
            for j in 0..<steps {
                let point = CGPoint(x: rect.minX + (CGFloat(i) + 0.5) * rect.width / CGFloat(steps),
                                    y: rect.minY + (CGFloat(j) + 0.5) * rect.height / CGFloat(steps))
                if let window = windows.first(where: { $0.bounds.contains(point) }) {
                    hits[window.id, default: 0] += 1
                }
            }
        }
        guard let best = hits.max(by: { $0.value < $1.value }),
              let window = windows.first(where: { $0.id == best.key }) else { return .none }
        let fill = Double(best.value) / Double(steps * steps)
        let overlap = window.bounds.intersection(rect)
        let windowArea = Double(window.bounds.width * window.bounds.height)
        let share = overlap.isNull || windowArea <= 0 ? 0 : Double(overlap.width * overlap.height) / windowArea
        return CaptureSource(app: window.app.isEmpty ? nil : window.app, windowTitle: window.title.isEmpty ? nil : window.title,
                             fill: fill, share: min(1, share))
    }
}

// MARK: - Reading the picture

/// One line of text found in a picture.
struct TextPiece: Sendable, Equatable {
    var text: String
    /// Normalized, bottom-left origin (Vision's).
    var box: CGRect
}

/// Everything known about a capture before it's named.
struct SmartNameAnalysis: Sendable {
    var lines: [TextPiece] = []
    var labels: [String] = []
    var qrCodes: [String] = []
    var source: CaptureSource = .none

    /// The text top to bottom, one line per line.
    var text: String { lines.map(\.text).joined(separator: "\n") }
}

/// The name a capture gets.
struct SmartName: Sendable, Equatable {
    /// "Quarterly plan"
    var title: String
    /// "Notes"; nil when no app window was clearly in the capture.
    var app: String?
    /// Extra words for Spotlight.
    var keywords: [String]
    /// The text that was read, for searching the history.
    var text: String
    /// What wrote the title: "Apple Intelligence", "Claude" or "Screen text".
    var engine: String
}

/// A CGImage that can cross into background work (CGImage is immutable).
struct SendableImage: @unchecked Sendable {
    let image: CGImage
}

enum SmartNamer {
    // MARK: Analysis

    static func analyze(_ image: CGImage, source: CaptureSource) -> SmartNameAnalysis {
        var analysis = SmartNameAnalysis(source: source)
        let prepared = TextRecognizer.prepared(image)
        var raw: [(box: CGRect, text: String)] = []
        for attempt in TextRecognizer.Attempt.allCases {
            if let pieces = try? TextRecognizer.read(prepared, attempt: attempt, options: .fromSettings) {
                raw = pieces
                break
            }
        }
        let aspect = prepared.height > 0 ? Double(prepared.width) / Double(prepared.height) : 1
        analysis.lines = lines(from: raw, aspect: aspect)
        analysis.labels = labels(in: image)
        analysis.qrCodes = TextRecognizer.qrCodes(in: image)
        return analysis
    }

    /// Joins Vision's pieces into lines (top to bottom), keeping columns apart and big and small text apart.
    /// `aspect` is the picture's width ÷ height, to compare horizontal gaps with text heights.
    static func lines(from raw: [(box: CGRect, text: String)], aspect: Double) -> [TextPiece] {
        let sorted = raw
            .map { (box: $0.box, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.text.isEmpty && $0.box.height > 0 }
            .sorted { $0.box.midY > $1.box.midY }
        var rows: [[(box: CGRect, text: String)]] = []
        for piece in sorted {
            if let last = rows.last?.last,
               abs(last.box.midY - piece.box.midY) < max(last.box.height, piece.box.height) * 0.5,
               max(last.box.height, piece.box.height) / min(last.box.height, piece.box.height) < 1.5 {
                rows[rows.count - 1].append(piece)
            } else {
                rows.append([piece])
            }
        }
        var result: [TextPiece] = []
        for row in rows {
            var current: TextPiece?
            for piece in row.sorted(by: { $0.box.minX < $1.box.minX }) {
                if var line = current {
                    let gap = Double(piece.box.minX - line.box.maxX) * aspect
                    if gap < Double(max(line.box.height, piece.box.height)) * 2.2 {
                        line.text += " " + piece.text
                        line.box = line.box.union(piece.box)
                        current = line
                        continue
                    }
                    result.append(line)
                }
                current = TextPiece(text: piece.text, box: piece.box)
            }
            if let current { result.append(current) }
        }
        return result
    }

    /// What Vision thinks is in the picture ("dog", "beach"), leaving out words every screenshot gets.
    static func labels(in image: CGImage) -> [String] {
        let request = VNClassifyImageRequest()
        let handler = VNImageRequestHandler(cgImage: TextRecognizer.prepared(image, maxSide: 1024), orientation: .up, options: [:])
        guard (try? handler.perform([request])) != nil else { return [] }
        let generic: Set<String> = ["document", "text", "screenshot", "paper", "illustration", "illustrations", "graphic",
                                    "graphics", "computer", "electronics", "monitor", "screen", "display", "web", "website",
                                    "machine", "structure", "material", "textile", "pattern", "art", "drawing", "diagram",
                                    "label", "printed", "page", "sign", "logo", "font", "brand", "cartoon", "rectangle",
                                    "line", "number", "symbol", "conveyance", "indoor", "outdoor", "consumer"]
        var found: [String] = []
        for observation in request.results ?? [] where observation.confidence >= 0.3 {
            let label = observation.identifier.replacingOccurrences(of: "_", with: " ")
            let words = label.lowercased().split(separator: " ").map(String.init)
            guard !words.contains(where: { generic.contains($0) }), !found.contains(label) else { continue }
            found.append(label)
            if found.count == 4 { break }
        }
        return found
    }

    // MARK: The words in a name

    /// Lines that are just menu or toolbar words, times, or symbols.
    static func isUsefulLine(_ text: String) -> Bool {
        let letters = text.filter(\.isLetter).count
        guard letters >= 3, Double(letters) / Double(max(1, text.count)) >= 0.45 else { return false }
        let chrome: Set<String> = ["file", "edit", "view", "window", "help", "history", "bookmarks", "format", "insert",
                                   "tools", "go", "profiles", "tab", "share", "search", "cancel", "done", "ok", "back",
                                   "forward", "close", "settings", "more", "menu", "home", "new", "open", "save",
                                   "untitled", "favorites", "reload", "file edit view", "sign in", "log in"]
        let lower = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        if chrome.contains(lower) { return false }
        // "File Edit View History Bookmarks" (a menu bar).
        let words = lower.split(separator: " ").map(String.init)
        if words.count >= 3, words.allSatisfy({ chrome.contains($0) }) { return false }
        return true
    }

    /// The headline: the biggest useful text, nearer the top counting for a little more.
    /// With `strongOnly`, only text clearly bigger than the rest (a real heading) counts.
    static func headline(_ lines: [TextPiece], strongOnly: Bool = false) -> String? {
        let candidates = lines.filter { isUsefulLine($0.text) }
        guard !candidates.isEmpty else { return nil }
        let heights = lines.map(\.box.height).sorted()
        let median = heights[heights.count / 2]
        func score(_ line: TextPiece) -> Double {
            let words = line.text.split(separator: " ").count
            let wordFactor = words == 1 ? 0.75 : (words > 12 ? 0.75 : 1)
            return Double(line.box.height) * (0.75 + 0.5 * Double(line.box.midY)) * wordFactor
        }
        let ranked = candidates.sorted { score($0) > score($1) }
        let best = ranked[0]
        if strongOnly, best.box.height < median * 1.45 { return nil }
        var title = tidy(best.text)
        // A one-word heading ("Downloads") reads better with the line that goes with it.
        if best.text.split(separator: " ").count == 1, best.text.count < 14,
           let next = ranked.dropFirst().first(where: { $0.box.height >= best.box.height * 0.65
               && abs($0.box.midY - best.box.midY) < best.box.height * 6 && tidy($0.text) != title }) {
            title += " - " + tidy(next.text)
        }
        return limit(title, to: 70)
    }

    /// Strips bullets and stray punctuation from the ends, and squeezes spaces.
    static func tidy(_ text: String) -> String {
        let squeezed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let ends = CharacterSet(charactersIn: "•·●○▪-–—|:;,.>*#_~/\\\"'“”‘’`").union(.whitespaces)
        return squeezed.trimmingCharacters(in: ends)
    }

    /// At most `count` characters, cut at a word.
    static func limit(_ text: String, to count: Int) -> String {
        guard text.count > count else { return text }
        let cut = String(text.prefix(count))
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > count / 2 {
            return String(cut[..<space]).trimmingCharacters(in: .whitespaces)
        }
        return cut
    }

    /// A window title without the app's name, notification counts, "Edited" and e-mail addresses.
    /// nil when nothing specific is left ("Untitled", "New Tab", the app's own name).
    static func cleanTitle(_ raw: String?, app: String?) -> String? {
        guard var title = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        // "(3) Inbox", "Inbox (3,201)"
        title = title.replacingOccurrences(of: #"\(\d[\d,.]*\+?\)"#, with: "", options: .regularExpression)
        for suffix in ["— Edited", "- Edited", "– Edited", "— Locked", "(Edited)"] where title.hasSuffix(suffix) {
            title = String(title.dropLast(suffix.count))
        }
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: "•●*").union(.whitespaces))
        if title.hasPrefix("/") || title.hasPrefix("~/") { title = (title as NSString).lastPathComponent }
        let appName = app?.lowercased() ?? ""
        let separators = [" — ", " – ", " - ", " | ", " · "]
        var parts = [title]
        for separator in separators {
            parts = parts.flatMap { $0.components(separatedBy: separator) }
        }
        parts = parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { part in
            let lower = part.lowercased()
            if part.isEmpty { return false }
            if !appName.isEmpty, lower == appName || (lower.count >= 4 && appName.contains(lower)) { return false }
            if lower.range(of: #"^[^@\s]+@[^@\s]+\.[a-z]{2,}$"#, options: .regularExpression) != nil { return false }
            return !["google chrome", "safari", "firefox", "mozilla firefox", "microsoft edge", "brave", "arc", "opera"].contains(lower)
        }
        let joined = tidy(parts.joined(separator: " - "))
        let generic: Set<String> = ["", "untitled", "new tab", "start page", "favorites", "window", "home", "spinform",
                                    "new window", "document", "inbox", "general", "settings", "system settings"]
        guard !generic.contains(joined.lowercased()), joined.filter(\.isLetter).count >= 2 else { return nil }
        return limit(joined, to: 70)
    }

    /// Two names say the same thing when one contains the other or they share most words.
    static func overlaps(_ a: String, _ b: String) -> Bool {
        let x = a.lowercased(), y = b.lowercased()
        if x.contains(y) || y.contains(x) { return true }
        let wordsA = Set(x.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let wordsB = Set(y.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        guard !wordsA.isEmpty, !wordsB.isEmpty else { return false }
        return Double(wordsA.intersection(wordsB).count) / Double(min(wordsA.count, wordsB.count)) >= 0.6
    }

    /// The app to name, when its window is clearly what was captured.
    static func appLabel(_ source: CaptureSource) -> String? {
        guard let app = source.app?.trimmingCharacters(in: .whitespaces), !app.isEmpty, source.fill >= 0.25 else { return nil }
        let name = app.hasSuffix(".app") ? String(app.dropLast(4)) : app
        let skip: Set<String> = ["spinform", "transmute", "window server", "dock", "screencaptureui", "loginwindow"]
        return skip.contains(name.lowercased()) ? nil : name
    }

    /// A title from the screen's text, the window's title and what's in the picture, with no language model.
    static func localTitle(_ analysis: SmartNameAnalysis) -> String? {
        let source = analysis.source
        let window = cleanTitle(source.windowTitle, app: source.app)
        let isTheWindow = source.share >= 0.5 && source.fill >= 0.5
        var parts: [String] = []
        if isTheWindow, let window {
            parts.append(window)
            // A real heading adds to a short window title ("Budget" + "Revenue by region").
            if window.count < 28, let heading = headline(analysis.lines, strongOnly: true), !overlaps(heading, window) {
                parts.append(heading)
            }
        } else {
            if let heading = headline(analysis.lines) { parts.append(heading) }
            if let window, source.fill >= 0.4, !parts.contains(where: { overlaps($0, window) }) {
                parts.append(window)
            }
        }
        if parts.isEmpty, let code = analysis.qrCodes.first {
            let host = URL(string: code)?.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
            parts.append("QR code" + (host.map { " " + $0 } ?? ""))
        }
        if parts.isEmpty, !analysis.labels.isEmpty {
            parts.append(analysis.labels.prefix(2).joined(separator: " and ").capitalizedFirst)
        }
        guard !parts.isEmpty else { return nil }
        return limit(parts.joined(separator: " - "), to: 100)
    }

    /// Up to `count` words from the text for Spotlight, most frequent and biggest first.
    static func keywords(from lines: [TextPiece], count: Int = 12) -> [String] {
        let stop: Set<String> = ["the", "and", "for", "with", "this", "that", "from", "your", "you", "are", "was", "were",
                                 "will", "have", "has", "not", "but", "all", "can", "our", "out", "its", "into", "more",
                                 "also", "than", "then", "they", "them", "these", "those", "what", "when", "where",
                                 "which", "who", "why", "how", "about", "there", "their", "would", "could", "should",
                                 "been", "being", "just", "only", "some", "such", "very", "each", "other", "here"]
        var scores: [String: (word: String, score: Double)] = [:]
        for line in lines {
            for token in line.text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                let word = String(token)
                let lower = word.lowercased()
                let letters = word.filter(\.isLetter).count
                let digits = word.filter(\.isNumber).count
                guard (letters >= 3 || digits >= 3), word.count <= 32, !stop.contains(lower) else { continue }
                let weight = 1 + Double(line.box.height) * 20
                scores[lower] = (scores[lower]?.word ?? word, (scores[lower]?.score ?? 0) + weight)
            }
        }
        return scores.values.sorted { $0.score > $1.score }.prefix(count).map(\.word)
    }

    // MARK: Naming

    /// Names a capture. Never throws: nil means "keep the name it has".
    static func name(_ image: CGImage, source: CaptureSource, settings: SmartNameSettings) async -> SmartName? {
        let picture = SendableImage(image: image)
        let analysis = await Task.detached(priority: .userInitiated) { analyze(picture.image, source: source) }.value
        let app = appLabel(source)
        var words = keywords(from: analysis.lines)
        var title: String?
        var engine = "Screen text"

        if settings.engine == .claude, let key = settings.claudeKey, !key.isEmpty {
            let context = describe(analysis, app: app)
            if let reply = try? await Deadline.run(45, "Naming with Claude", {
                try await ClaudeNamer.name(picture.image, context: context, model: settings.claudeModel, key: key)
            }), let cleaned = cleanModelTitle(reply.title, app: app) {
                title = cleaned
                engine = "Claude"
                words = Array((reply.keywords.map { tidy($0) }.filter { !$0.isEmpty } + words).prefix(16))
            }
        }
        if title == nil, hasSomethingToSay(analysis), AppleIntelligence.status == .ready {
            let prompt = describe(analysis, app: app)
            if let reply = try? await Deadline.run(12, "Naming with Apple Intelligence", {
                try await AppleIntelligence.respond(to: prompt, instructions: AppleIntelligence.namingInstructions)
            }), let cleaned = cleanModelTitle(reply, app: app) {
                title = cleaned
                engine = "Apple Intelligence"
            }
        }
        if title == nil { title = localTitle(analysis) }
        // Nothing to read at all, but it's clearly a window of some app.
        if title == nil, app != nil { title = "Screenshot" }
        guard let title else { return nil }
        return SmartName(title: title, app: app, keywords: words, text: String(analysis.text.prefix(4000)), engine: engine)
    }

    static func hasSomethingToSay(_ analysis: SmartNameAnalysis) -> Bool {
        !analysis.lines.isEmpty || !analysis.labels.isEmpty || !analysis.qrCodes.isEmpty
            || cleanTitle(analysis.source.windowTitle, app: analysis.source.app) != nil
    }

    /// What a language model is told about the capture.
    static func describe(_ analysis: SmartNameAnalysis, app: String?) -> String {
        var parts: [String] = []
        if let app { parts.append("App: \(app)") }
        if let window = cleanTitle(analysis.source.windowTitle, app: analysis.source.app) {
            let note = analysis.source.share >= 0.5 ? "" : " (the screenshot shows only part of this window)"
            parts.append("Window title: \(window)\(note)")
        }
        if let heading = headline(analysis.lines) { parts.append("Largest text: \(heading)") }
        let text = analysis.lines.map(\.text).joined(separator: "\n")
        if !text.isEmpty { parts.append("Text in the screenshot, top to bottom:\n\(String(text.prefix(1500)))") }
        if !analysis.labels.isEmpty { parts.append("Things seen in the picture: \(analysis.labels.joined(separator: ", "))") }
        if !analysis.qrCodes.isEmpty { parts.append("QR code: \(analysis.qrCodes[0].prefix(120))") }
        if parts.isEmpty { parts.append("(No text could be read.)") }
        return parts.joined(separator: "\n") + "\n\nName:"
    }

    /// A model's reply as a title, or nil when it isn't one (an apology, an empty line, a paragraph).
    static func cleanModelTitle(_ reply: String, app: String?) -> String? {
        guard var line = reply.split(whereSeparator: \.isNewline).map(String.init)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        for prefix in ["name:", "title:", "file name:", "filename:", "screenshot name:"] where line.lowercased().hasPrefix(prefix) {
            line = String(line.dropFirst(prefix.count))
        }
        line = line.replacingOccurrences(of: #"\.(png|jpe?g|heic|tiff?)$"#, with: "", options: [.regularExpression, .caseInsensitive])
        line = tidy(line)
        let lower = line.lowercased()
        let refusals = ["sorry", "i can't", "i cannot", "i can not", "unable to", "as an ai", "i'm not able", "i am not able"]
        guard line.count >= 2, line.count <= 140, !refusals.contains(where: { lower.contains($0) }) else { return nil }
        let words = line.split(separator: " ")
        if words.count > 12 { line = words.prefix(10).joined(separator: " ") }
        // "Quarterly plan in Notes" when the app is added anyway.
        if let app, line.lowercased().hasSuffix(" in \(app.lowercased())") {
            line = String(line.dropLast(app.count + 4))
        }
        return limit(line, to: 100)
    }

    /// "Quarterly plan (Notes) 2026-12-22 at 12.14.05": the title, the app unless the title says it, and the time.
    static func fileBase(_ name: SmartName, date: Date, keepDate: Bool) -> String {
        var base = safe(name.title, maxBytes: 150)
        if let app = name.app.map({ safe($0, maxBytes: 40) }), !app.isEmpty, !base.lowercased().contains(app.lowercased()) {
            base += " (\(app))"
        }
        if keepDate { base += " " + CaptureFiles.stamp(date) }
        return base.isEmpty ? CaptureFiles.baseName(date: date) : base
    }

    /// Text that works as a file name here and on other systems: no slashes, colons, control characters
    /// or characters Windows refuses; no invisible or direction-changing characters; no leading dot;
    /// at most `maxBytes` bytes of UTF-8, cut at a character.
    static func safe(_ text: String, maxBytes: Int) -> String {
        let scalars = Array(text.unicodeScalars)
        var result = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            let value = scalar.value
            switch scalar {
            case ":":
                // "10:30" reads as "10.30" (like macOS's own screenshot names), "Re: Lunch" as "Re - Lunch".
                let before = index > 0 ? scalars[index - 1] : nil
                let after = index + 1 < scalars.count ? scalars[index + 1] : nil
                if let before, let after, CharacterSet.decimalDigits.contains(before), CharacterSet.decimalDigits.contains(after) {
                    result.append(".")
                } else if let after, CharacterSet.whitespaces.contains(after) {
                    result.append(contentsOf: " -".unicodeScalars)
                } else {
                    result.append("-")
                }
            case "/", "\\", "|":
                result.append("-")
            case "<", ">", "\"", "?", "*":
                continue
            default:
                // Invisible characters and direction overrides (which can disguise a name) go; joiners stay,
                // since emoji and some scripts need them.
                if [0x00AD, 0x061C, 0x200B, 0x200E, 0x200F, 0xFEFF].contains(value) || (0x202A...0x202E).contains(value)
                    || (0x2060...0x2064).contains(value) || (0x2066...0x2069).contains(value) {
                    continue
                } else if value < 0x20 || (0x7F...0x9F).contains(value) || CharacterSet.newlines.contains(scalar) {
                    result.append(" ")
                } else {
                    result.append(scalar)
                }
            }
        }
        var name = String(result).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". -").union(.whitespaces))
        while name.utf8.count > maxBytes, !name.isEmpty {
            name.removeLast()
        }
        return name.trimmingCharacters(in: CharacterSet(charactersIn: " -"))
    }

    // MARK: Files

    /// Renames `url` to `base` (keeping its extension) in the same folder. nil when it's gone or can't be renamed.
    static func rename(_ url: URL, to base: String) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        if url.deletingPathExtension().lastPathComponent == base { return url }
        let target = OutputPaths.unique(in: url.deletingLastPathComponent(), base: base, ext: url.pathExtension)
        do {
            try fm.moveItem(at: url, to: target)
            return target
        } catch {
            return nil
        }
    }

    /// A Finder comment and keywords, which Spotlight indexes, so the file can be found by what's in it.
    static func tagForSpotlight(_ url: URL, _ name: SmartName) {
        var comment = name.title
        if let app = name.app { comment += " · \(app)" }
        let text = name.text.split(whereSeparator: \.isNewline).joined(separator: " · ")
        if !text.isEmpty { comment += "\n" + String(text.prefix(1200)) }
        setPlistAttribute(url, "com.apple.metadata:kMDItemFinderComment", comment)
        let keywords = Array(([name.title] + (name.app.map { [$0] } ?? []) + name.keywords).prefix(20))
        setPlistAttribute(url, "com.apple.metadata:kMDItemKeywords", keywords)
    }

    static func setPlistAttribute(_ url: URL, _ attribute: String, _ value: Any) {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0) else { return }
        _ = data.withUnsafeBytes { bytes in
            setxattr(url.path, attribute, bytes.baseAddress, data.count, 0, 0)
        }
    }

    static func plistAttribute(_ url: URL, _ attribute: String) -> Any? {
        let size = getxattr(url.path, attribute, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(url.path, attribute, $0.baseAddress, size, 0, 0) }
        guard read == size else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
    }
}

extension String {
    /// "dog and beach" → "Dog and beach".
    var capitalizedFirst: String {
        guard let first else { return self }
        return first.uppercased() + dropFirst()
    }
}

// MARK: - Apple Intelligence

/// Apple's on-device language model (macOS 26 or later, with Apple Intelligence turned on).
enum AppleIntelligence {
    enum Status: Equatable {
        case ready, turnedOff, notEligible, downloading, needsNewerMacOS, unavailable
    }

    static let namingInstructions = """
        You name screenshot files so they are easy to find later by searching. Reply with only the name: \
        3 to 8 words that say specifically what the screenshot shows, in the language of its text. \
        Use specific words from the screenshot when there are some, such as names, titles, products, \
        places, or order and invoice numbers. Don't include the app's name, a date, quotes, emoji, \
        a file extension or a full stop.
        """

    static var status: Status {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return .ready
            case .unavailable(let reason):
                switch reason {
                case .appleIntelligenceNotEnabled: return .turnedOff
                case .deviceNotEligible: return .notEligible
                case .modelNotReady: return .downloading
                @unknown default: return .unavailable
                }
            @unknown default:
                return .unavailable
            }
        }
        #endif
        return .needsNewerMacOS
    }

    /// True when this copy of Spinform was built with Apple Intelligence support (the macOS 26 SDK).
    static var isBuiltIn: Bool {
        #if canImport(FoundationModels)
        return true
        #else
        return false
        #endif
    }

    static func respond(to prompt: String, instructions: String) async throws -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            // A new session each time: a session remembers earlier turns, and names shouldn't influence each other.
            let session = LanguageModelSession(instructions: instructions)
            let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 48)
            let response = try await session.respond(to: prompt, options: options)
            return response.content
        }
        #endif
        throw ConversionError("Apple Intelligence isn't available on this Mac.")
    }
}

// MARK: - Claude

/// Claude names the picture itself. Raw HTTP to the Messages API (there's no official Swift SDK).
enum ClaudeNamer {
    static let defaultModel = "claude-opus-5-6"
    static let models: [(id: String, label: String)] = [
        ("claude-opus-5-6", "Claude Opus 5.6 (most accurate)"),
        ("claude-sonnet-5-6", "Claude Sonnet 5.6"),
        ("claude-haiku-5-5", "Claude Haiku 5.5 (fastest, cheapest)"),
    ]
    static let apiVersion = "2026-10-21"

    struct Reply: Decodable, Sendable {
        let title: String
        let keywords: [String]
    }

    static let instructions = """
        You name screenshot files so they are easy to find later by searching. Look at the screenshot and reply with:
        title: 3 to 8 words that say specifically what it shows, in the language of its text. Use specific words \
        from the screenshot when there are some, such as names, titles, products, places, or order and invoice numbers. \
        Don't include the app's name, a date, quotes, emoji or a file extension.
        keywords: up to 8 more words someone might search for to find this screenshot, not already in the title.
        """

    static var schema: [String: Any] {
        let title: [String: Any] = ["type": "string"]
        let keywords: [String: Any] = ["type": "array", "items": ["type": "string"]]
        let properties: [String: Any] = ["title": title, "keywords": keywords]
        return ["type": "object", "properties": properties, "required": ["title", "keywords"], "additionalProperties": false]
    }

    /// The request body, separate so the self-test can check its shape without a network.
    static func body(imageBase64: String, context: String, model: String) -> [String: Any] {
        let image: [String: Any] = ["type": "image",
                                    "source": ["type": "base64", "media_type": "image/jpeg", "data": imageBase64]]
        let text: [String: Any] = ["type": "text", "text": context]
        let message: [String: Any] = ["role": "user", "content": [image, text]]
        let format: [String: Any] = ["type": "json_schema", "schema": schema]
        let output: [String: Any] = ["effort": "low", "format": format]
        var body: [String: Any] = ["model": model, "max_tokens": 4000, "system": instructions,
                                   "output_config": output, "messages": [message]]
        // A declined request is re-run on another model on Anthropic's side (Haiku has no fallback).
        if usesFallbacks(model) { body["fallbacks"] = "default" }
        return body
    }

    static func usesFallbacks(_ model: String) -> Bool { !model.contains("haiku") }

    static func makeRequest(path: String, key: String, model: String? = nil) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com\(path)")!, timeoutInterval: 40)
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue(apiVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        if let model, usesFallbacks(model) {
            request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        return request
    }

    static func name(_ image: CGImage, context: String, model: String, key: String) async throws -> Reply {
        guard let jpeg = jpegData(image, maxSide: 1568) else { throw ConversionError("Couldn't prepare the picture.") }
        var request = makeRequest(path: "/v1/messages", key: key, model: model)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body(imageBase64: jpeg.base64EncodedString(),
                                                                           context: context, model: model))
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw ConversionError(errorMessage(data, status: status)) }
        return try parse(data)
    }

    /// The title and keywords from a Messages API response; throws unless Claude finished normally.
    static func parse(_ data: Data) throws -> Reply {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConversionError("Claude's answer couldn't be read.")
        }
        let stop = json["stop_reason"] as? String ?? ""
        // refusal, max_tokens, schema_enforcement_failed: the output can't be trusted.
        guard stop == "end_turn" else { throw ConversionError("Claude stopped early (\(stop)).") }
        let texts = (json["content"] as? [[String: Any]] ?? [])
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
        guard let last = texts.last, let reply = try? JSONDecoder().decode(Reply.self, from: Data(last.utf8)) else {
            throw ConversionError("Claude's answer wasn't a name.")
        }
        return reply
    }

    static func errorMessage(_ data: Data, status: Int) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = json["error"] as? [String: Any], let message = error["message"] as? String {
            return "Claude: \(message) (\(status))"
        }
        switch status {
        case 401: return "Claude didn't accept the API key."
        case 429: return "Claude is busy or the account's limit was reached."
        default: return "Claude couldn't be reached (\(status))."
        }
    }

    /// Checks a key without spending anything (lists one model).
    static func check(key: String) async -> String? {
        var request = makeRequest(path: "/v1/models?limit=1", key: key)
        request.httpMethod = "GET"
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return status == 200 ? nil : errorMessage(data, status: status)
        } catch {
            return error.localizedDescription
        }
    }

    /// A JPEG no bigger than `maxSide` on its long side (Claude scales anything larger down anyway).
    static func jpegData(_ image: CGImage, maxSide: Int) -> Data? {
        let longest = max(image.width, image.height)
        var source = image
        if longest > maxSide {
            let scale = Double(maxSide) / Double(longest)
            let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = ctx.makeImage() else { return nil }
            source = scaled
        }
        return try? ImageConverter.data(from: source, type: .jpeg, quality: 0.8)
    }
}

/// The Anthropic API key, kept in the login keychain.
@MainActor
enum ClaudeKey {
    private static let service = "Spinform Claude API key"
    private static let account = "anthropic"
    private static var cached: String??

    static var value: String? {
        if let cached { return cached }
        let found = read()
        cached = .some(found)
        return found
    }

    static func save(_ key: String?) {
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        if !trimmed.isEmpty {
            var add = base
            add[kSecValueData as String] = Data(trimmed.utf8)
            add[kSecAttrLabel as String] = service
            SecItemAdd(add as CFDictionary, nil)
        }
        cached = .some(trimmed.isEmpty ? nil : trimmed)
    }

    private static func read() -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Naming captures as they're saved

/// Names each new capture in the background, renames its file, and keeps track of where it went, so a
/// quick access card or editor that still has the old name finds the file.
@MainActor
final class SmartNames: ObservableObject {
    static let shared = SmartNames()

    struct Outcome: Equatable {
        var url: URL
        var name: SmartName
    }

    /// By the URL each capture was first saved under.
    @Published private(set) var outcomes: [URL: Outcome] = [:]
    @Published private(set) var pending: Set<URL> = []
    private var tasks: [URL: Task<Void, Never>] = [:]
    private var held: Set<URL> = []
    /// Replaces the real namer (the self-test uses it to control timing).
    var namer: ((CGImage, CaptureSource, SmartNameSettings) async -> SmartName?)?

    static var isOn: Bool { UserDefaults.standard.bool(forKey: Prefs.smartNames) }

    func resolve(_ url: URL) -> URL { outcomes[url]?.url ?? url }
    func name(for url: URL) -> SmartName? { outcomes[url]?.name }
    func isNaming(_ url: URL) -> Bool { pending.contains(url) }

    /// Starts naming a capture that was just stored at `file` (the capture folder, or the history when it
    /// isn't saved). Returns false when smart names are off. `done` gets the file's final URL either way.
    @discardableResult
    func start(image: CGImage, file: URL, savedToFolder: Bool, historyID: UUID?, source: CaptureSource,
               date: Date = Date(), settings: SmartNameSettings? = nil, done: ((URL) -> Void)? = nil) -> Bool {
        let settings = settings ?? SmartNameSettings.current
        guard settings.enabled else { return false }
        pending.insert(file)
        let picture = SendableImage(image: image)
        let namer = self.namer
        tasks[file] = Task { [weak self] in
            let name: SmartName?
            if let namer {
                name = await namer(picture.image, source, settings)
            } else {
                name = await SmartNamer.name(picture.image, source: source, settings: settings)
            }
            self?.finish(file: file, name: name, savedToFolder: savedToFolder, historyID: historyID, date: date,
                         keepDate: settings.keepDate, done: done)
        }
        return true
    }

    private func finish(file: URL, name: SmartName?, savedToFolder: Bool, historyID: UUID?, date: Date,
                        keepDate: Bool, done: ((URL) -> Void)?) {
        pending.remove(file)
        tasks[file] = nil
        let wasHeld = held.remove(file) != nil
        guard let name else {
            done?(file)
            return
        }
        var final = file
        if savedToFolder, !wasHeld {
            if let renamed = SmartNamer.rename(file, to: SmartNamer.fileBase(name, date: date, keepDate: keepDate)) {
                final = renamed
            }
        }
        if FileManager.default.fileExists(atPath: final.path) { SmartNamer.tagForSpotlight(final, name) }
        if let historyID { CaptureHistory.shared.describe(historyID, name: name) }
        outcomes[file] = Outcome(url: final, name: name)
        done?(final)
    }

    /// The capture's file once its name is settled: waits up to `wait` seconds, then keeps the current
    /// name so whatever is about to open the file finds it where it is.
    func settled(_ url: URL, wait: Double = 2.5) async -> URL {
        if let task = tasks[url] {
            _ = try? await Deadline.run(wait, "Naming the capture") { await task.value }
            if pending.contains(url) { return hold(url) }
        }
        return resolve(url)
    }

    /// Keeps the name the file has now (it's being dragged or opened); the title is still kept for search.
    @discardableResult
    func hold(_ url: URL) -> URL {
        if pending.contains(url) {
            held.insert(url)
            return url
        }
        return resolve(url)
    }

    /// The name to suggest in a save panel.
    func suggestedFileName(for url: URL, date: Date = Date()) -> String? {
        guard let found = name(for: url) else { return nil }
        let ext = resolve(url).pathExtension
        let base = SmartNamer.fileBase(found, date: date, keepDate: UserDefaults.standard.bool(forKey: Prefs.smartNamesKeepDate))
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    /// Waits for every capture being named (for the self-test).
    func waitForAll() async {
        for task in Array(tasks.values) { await task.value }
    }
}

// MARK: - Renaming screenshots that already exist

@MainActor
enum ScreenshotRenamer {
    /// Picks images and names each one by what's in it (keeping each file's own date).
    static func chooseAndRename() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Name Screenshots"
        panel.message = "Choose screenshots or other pictures. Each is renamed by what's in it; the date stays."
        panel.prompt = "Name"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff]
        panel.directoryURL = SystemScreenshotWatcher.screenshotFolder
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        Task { await rename(urls, settings: SmartNameSettings.current) }
    }

    /// Names each file in turn. Returns the new URLs (unchanged ones included).
    @discardableResult
    static func rename(_ urls: [URL], settings: SmartNameSettings, quiet: Bool = false) async -> [URL] {
        var results: [URL] = []
        var renamed = 0
        for (index, url) in urls.enumerated() {
            if !quiet, urls.count > 1 {
                Toast.show("Naming \(index + 1) of \(urls.count)…", detail: url.lastPathComponent, symbol: "sparkles")
            }
            guard let image = try? ImageConverter.loadCGImage(url),
                  let name = await SmartNamer.name(image, source: .none, settings: settings) else {
                results.append(url)
                continue
            }
            let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            let target = SmartNamer.rename(url, to: SmartNamer.fileBase(name, date: date, keepDate: settings.keepDate)) ?? url
            if target != url { renamed += 1 }
            SmartNamer.tagForSpotlight(target, name)
            results.append(target)
        }
        if !quiet {
            Toast.show(renamed == 1 ? "Named 1 picture" : "Named \(renamed) pictures",
                       detail: urls.count == renamed ? nil : "\(urls.count - renamed) kept their names", symbol: "sparkles")
            if !results.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(results) }
        }
        return results
    }
}

// MARK: - macOS's own screenshots

/// Watches the folder macOS saves ⌘⇧3 / ⌘⇧4 screenshots to and names each new one, when turned on in Settings.
@MainActor
final class SystemScreenshotWatcher {
    static let shared = SystemScreenshotWatcher()

    private var source: DispatchSourceFileSystemObject?
    private(set) var folder: URL?
    private var known: Set<String> = []
    private var scanTask: Task<Void, Never>?
    /// For the self-test: the settings to use instead of the saved ones.
    var settingsOverride: SmartNameSettings?
    /// Called with each file named (for the self-test).
    var onNamed: ((URL) -> Void)?

    /// Where macOS saves screenshots: the folder chosen in the Screenshot app, or the Desktop.
    static var screenshotFolder: URL {
        if let path = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"), !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    /// Starts or stops watching as Settings say.
    func update() {
        let on = UserDefaults.standard.bool(forKey: Prefs.smartNames)
            && UserDefaults.standard.bool(forKey: Prefs.smartNamesSystemShots)
        if on { watch(Self.screenshotFolder) } else { stop() }
    }

    func watch(_ folder: URL) {
        if self.folder == folder, source != nil { return }
        stop()
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        self.folder = folder
        // Only screenshots taken from now on.
        known = Set(currentFiles(in: folder).map(\.path))
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .link],
                                                               queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.scheduleScan() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source
    }

    func stop() {
        source?.cancel()
        source = nil
        folder = nil
        scanTask?.cancel()
        scanTask = nil
    }

    private func currentFiles(in folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey],
                                                      options: [.skipsHiddenFiles])) ?? []
    }

    /// macOS writes a screenshot in a few steps; look once things have settled.
    private func scheduleScan() {
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            await self?.scan()
        }
    }

    private func scan() async {
        guard let folder else { return }
        for url in currentFiles(in: folder) where !known.contains(url.path) {
            known.insert(url.path)
            guard Self.isScreenshot(url), FileKind.of(url) == .image else { continue }
            await nameScreenshot(url)
        }
    }

    /// macOS marks its screenshots in their extended attributes (as Spotlight's kMDItemIsScreenCapture).
    nonisolated static func isScreenshot(_ url: URL) -> Bool {
        getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) >= 0
    }

    private func nameScreenshot(_ url: URL) async {
        // Wait until the file stops growing.
        var size = OutputPaths.fileSize(url)
        for _ in 0..<20 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            let now = OutputPaths.fileSize(url)
            if now == size, now > 0 { break }
            size = now
        }
        guard let image = try? ImageConverter.loadCGImage(url) else { return }
        let settings = settingsOverride ?? SmartNameSettings.current
        guard settings.enabled else { return }
        let source = Self.source(of: url)
        guard let name = await SmartNamer.name(image, source: source, settings: settings) else { return }
        let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        guard let renamed = SmartNamer.rename(url, to: SmartNamer.fileBase(name, date: date, keepDate: settings.keepDate)) else { return }
        known.insert(renamed.path)
        SmartNamer.tagForSpotlight(renamed, name)
        onNamed?(renamed)
    }

    /// The window under the area macOS says it captured (kMDItemScreenCaptureGlobalRect).
    private static func source(of url: URL) -> CaptureSource {
        guard let numbers = SmartNamer.plistAttribute(url, "com.apple.metadata:kMDItemScreenCaptureGlobalRect") as? [NSNumber],
              numbers.count == 4 else { return .none }
        let rect = CGRect(x: numbers[0].doubleValue, y: numbers[1].doubleValue,
                          width: numbers[2].doubleValue, height: numbers[3].doubleValue)
        let windows = CaptureSourceFinder.windows()
        var source = CaptureSourceFinder.source(forCGRect: rect, in: windows)
        if (SmartNamer.plistAttribute(url, "com.apple.metadata:kMDItemScreenCaptureType") as? String) == "window" {
            source.share = max(source.share, 0.9)
        }
        return source
    }
}
