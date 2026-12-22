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
    /// Why a better engine wasn't used, when one was tried ("Apple Intelligence took too long").
    var note: String? = nil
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
        // A big heading that wraps onto two or three lines is one heading ("PLEASE RECORD" / "UNBOXING VIDEO").
        let block = best.box.height >= median * 1.3 ? headingBlock(best, in: candidates) : [best]
        var title = tidy(block.map { tidy($0.text) }.joined(separator: " "))
        // A one-word heading ("Downloads") reads better with the line that goes with it.
        if block.count == 1, best.text.split(separator: " ").count == 1, best.text.count < 14,
           let next = ranked.dropFirst().first(where: { $0.box.height >= best.box.height * 0.65
               && abs($0.box.midY - best.box.midY) < best.box.height * 6 && tidy($0.text) != title }) {
            title += " - " + tidy(next.text)
        }
        return limit(title, to: 70)
    }

    /// The lines of a heading that wraps: same size, one right under the other, lined up.
    static func headingBlock(_ best: TextPiece, in lines: [TextPiece]) -> [TextPiece] {
        func continues(_ line: TextPiece, from edge: TextPiece, below: Bool) -> Bool {
            let ratio = line.box.height / edge.box.height
            guard ratio > 0.8, ratio < 1.25, line.text.split(separator: " ").count <= 8 else { return false }
            let gap = below ? edge.box.minY - line.box.maxY : line.box.minY - edge.box.maxY
            guard gap > -edge.box.height * 0.3, gap < edge.box.height * 0.9 else { return false }
            let overlap = min(line.box.maxX, edge.box.maxX) - max(line.box.minX, edge.box.minX)
            return overlap > min(line.box.width, edge.box.width) * 0.3
        }
        var block = [best]
        while block.count < 3 {
            if let last = block.last, let next = lines.first(where: { !block.contains($0) && continues($0, from: last, below: true) }) {
                block.append(next)
            } else if let first = block.first,
                      let previous = lines.first(where: { !block.contains($0) && continues($0, from: first, below: false) }) {
                block.insert(previous, at: 0)
            } else {
                break
            }
        }
        return block
    }

    /// "PLEASE RECORD UNBOXING VIDEO" → "Please record unboxing video". Short acronyms ("USB", "PDF") and
    /// codes with digits ("Q4", "B59") stay as they are; text with any small letters isn't touched.
    static func calmCaps(_ text: String) -> String {
        let letters = text.filter(\.isLetter)
        guard letters.count >= 4, !letters.contains(where: \.isLowercase), letters.contains(where: \.isUppercase) else { return text }
        let small: Set<String> = ["a", "an", "the", "and", "or", "of", "to", "in", "on", "for", "at", "by", "is", "it",
                                  "my", "you", "our", "we", "be", "no", "not", "as", "are", "all", "new", "how", "why",
                                  "get", "out", "off", "now", "up", "top", "day", "buy", "pay", "see", "per", "via", "vs"]
        var started = false
        var words: [String] = []
        for token in text.split(separator: " ", omittingEmptySubsequences: false) {
            var word = String(token)
            let wordLetters = word.filter(\.isLetter)
            if !wordLetters.isEmpty {
                if !word.contains(where: \.isNumber), wordLetters.count >= 4 || small.contains(wordLetters.lowercased()) {
                    word = started ? word.lowercased() : word.lowercased().capitalizedFirst
                }
                started = true
            }
            words.append(word)
        }
        return words.joined(separator: " ")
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
            if isPlaceholderName(part) { return false }
            return !["google chrome", "safari", "firefox", "mozilla firefox", "microsoft edge", "brave", "arc", "opera"].contains(lower)
        }.map(withoutViewerExtension)
        let joined = tidy(parts.joined(separator: " - "))
        let generic: Set<String> = ["", "untitled", "new tab", "start page", "favorites", "window", "home", "spinform",
                                    "new window", "document", "inbox", "general", "settings", "system settings"]
        guard !generic.contains(joined.lowercased()), joined.filter(\.isLetter).count >= 2 else { return nil }
        return limit(joined, to: 70)
    }

    /// File names that say nothing about what's in them: "98A6C213-5050-….png", "IMG_2041.HEIC",
    /// "Screenshot 2026-12-22 at 10.00.00", "image (3).png".
    static func isPlaceholderName(_ text: String) -> Bool {
        var name = text.trimmingCharacters(in: .whitespaces)
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty, ext.count <= 5, ext.allSatisfy({ $0.isLetter || $0.isNumber }) {
            name = (name as NSString).deletingPathExtension
        }
        let lower = name.lowercased().trimmingCharacters(in: .whitespaces)
        if lower.isEmpty { return true }
        let patterns = [
            #"^[0-9a-f]{8}(-?[0-9a-f]{4}){3}-?[0-9a-f]{12}$"#,                                  // a UUID
            #"^(?=.*[0-9])[0-9a-f_\-]{16,}$"#,                                                  // a long hash
            #"^(img|dsc|dscn|dscf|pxl|mvimg|vid|mov|photo|image|picture|pic|scan|download|file|untitled)[ _\-]?[0-9_\-\s()]*$"#,
            #"^(screenshot|screen shot|screen recording|spinform|cleanshot|capture|snip|snapshot)\b.*[0-9]"#,
            #"^[0-9_\-\s.()]+$"#,                                                               // only numbers
        ]
        return patterns.contains { lower.range(of: $0, options: .regularExpression) != nil }
    }

    /// "Team photo.heic" → "Team photo": the extension of a picture or PDF open in a viewer says nothing.
    static func withoutViewerExtension(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        let viewer: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "gif", "tif", "tiff", "webp", "bmp", "pdf"]
        guard viewer.contains(ext) else { return name }
        let base = (name as NSString).deletingPathExtension.trimmingCharacters(in: .whitespaces)
        return base.isEmpty ? name : base
    }

    // MARK: Documents

    /// Kinds of document, as their own text names them; more specific ones first.
    static let documentKinds = [
        "price list", "price chart", "rate card", "tariff card", "tax invoice", "proforma invoice", "invoice", "receipt",
        "quotation", "estimate", "purchase order", "order confirmation", "order summary", "bank statement",
        "account statement", "credit card statement", "boarding pass", "e-ticket", "itinerary", "booking confirmation",
        "reservation", "payslip", "pay slip", "salary slip", "electricity bill", "phone bill", "bill", "timetable",
        "agenda", "meeting notes", "minutes", "certificate", "agreement", "contract", "resume", "brochure",
        "spec sheet", "specifications", "datasheet", "checklist", "shopping list", "to-do list", "menu", "report",
        "schedule", "statement",
    ]

    /// The kind of document the text says it is ("Price list w.e.f. 08.09.2025" → "price list"). Only short lines
    /// that start with the kind count, so a chat that mentions "the report" isn't a report.
    static func documentKind(_ lines: [TextPiece]) -> String? {
        let heights = lines.map(\.box.height).sorted()
        let median = heights.isEmpty ? 0 : heights[heights.count / 2]
        let entries = lines.map { line -> (lower: String, original: String, big: Bool) in
            let squeezed = line.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            return (squeezed.lowercased(), squeezed, line.box.height >= median * 1.25)
        }.filter { $0.lower.split(separator: " ").count <= 6 }
        for kind in documentKinds {
            let specific = kind.contains(" ") || kind.contains("-")
            for entry in entries {
                let line = entry.lower
                guard line == kind || line.hasPrefix(kind + " ") || line.hasPrefix(kind + ":") else { continue }
                if specific { return kind }
                // One word like "Menu" or "Report" is a button as often as a title: it counts when it's
                // heading-sized, in capitals on its own ("INVOICE"), or numbered ("Invoice #4821").
                let rest = String(line.dropFirst(kind.count))
                let numbered = rest.range(of: #"^[:\s]*(#|no\.?|nr\.?|number)?\s*[0-9]"#, options: .regularExpression) != nil
                let capitals = line == kind && kind != "menu" && !entry.original.contains(where: \.isLowercase)
                if entry.big || capitals || numbered { return kind }
            }
        }
        return nil
    }

    /// The name the text keeps repeating, like a product in every row of a price list ("XEV 9e").
    static func repeatedSubject(_ lines: [TextPiece], minimum: Int = 3) -> String? {
        let stop: Set<String> = ["the", "and", "for", "with", "without", "this", "that", "from", "your", "you", "are",
                                 "was", "will", "have", "has", "not", "all", "can", "our", "per", "inc", "incl", "ltd",
                                 "total", "price", "prices", "amount", "tax", "taxes", "date", "name", "page", "road",
                                 "registration", "on", "of", "in", "to", "at", "by", "or", "no", "yes", "qty", "rs",
                                 "inr", "usd", "gst", "vat", "item", "items", "model", "variant"]
        var counts: [String: (text: [String: Int], count: Int)] = [:]
        func add(_ key: String, _ original: String) {
            var entry = counts[key] ?? ([:], 0)
            entry.count += 1
            entry.text[original, default: 0] += 1
            counts[key] = entry
        }
        func usable(_ word: Substring) -> Bool {
            let lower = word.lowercased()
            return word.count >= 2 && word.count <= 24 && word.contains(where: \.isLetter) && !stop.contains(lower)
        }
        for line in lines {
            let words = line.text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            for (index, word) in words.enumerated() where usable(word) {
                // Proper names and codes: capitals or digits ("XEV", "9e", "Galaxy", "S25").
                guard word.first?.isUppercase == true || word.contains(where: \.isNumber) else { continue }
                add(word.lowercased(), String(word))
                if index + 1 < words.count, usable(words[index + 1]) {
                    let pair = "\(word) \(words[index + 1])"
                    add(pair.lowercased(), pair)
                }
            }
        }
        // Pairs win over single words they contain when they come up about as often.
        let ranked = counts.filter { $0.value.count >= minimum }
            .sorted { a, b in
                let wa = Double(a.value.count) * (a.key.contains(" ") ? 1.1 : 1)
                let wb = Double(b.value.count) * (b.key.contains(" ") ? 1.1 : 1)
                return wa == wb ? a.key < b.key : wa > wb
            }
        guard let top = ranked.first else { return nil }
        return top.value.text.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }?.key
    }

    /// For documents that name their kind: "Mahindra XEV 9e price list" from the kind, the name the page
    /// repeats and the logo-sized word at the top.
    static func documentTitle(_ lines: [TextPiece]) -> String? {
        guard let kind = documentKind(lines) else { return nil }
        let subject = repeatedSubject(lines)
        let heights = lines.map(\.box.height).sorted()
        let median = heights.isEmpty ? 0 : heights[heights.count / 2]
        // A brand: the biggest one- or two-word text near the top, clearly bigger than the rest.
        let brand = lines
            .filter { $0.box.midY >= 0.7 && $0.box.height >= median * 1.4 && isUsefulLine($0.text) }
            .filter { line in
                let words = line.text.split(separator: " ")
                return words.count <= 2 && line.text.allSatisfy { $0.isLetter || $0 == " " || $0 == "-" || $0 == "&" }
            }
            .max { $0.box.height < $1.box.height }
            .map { tidy($0.text) }
            .flatMap { text -> String? in
                let lower = text.lowercased()
                if lower.contains(kind) || documentKinds.contains(lower) { return nil }
                if let subject, overlaps(text, subject) { return nil }
                return text.contains(where: \.isUppercase) ? calmCaps(text) : text.capitalizedFirst
            }
        var parts: [String] = []
        if let brand { parts.append(brand) }
        if let subject { parts.append(calmCaps(subject)) }
        parts.append(parts.isEmpty ? kind.capitalizedFirst : kind)
        return limit(parts.joined(separator: " "), to: 70)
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
        let document = documentTitle(analysis.lines)
        var parts: [String] = []
        if let document {
            // A price list, invoice or ticket: what it is and what it's for, not its first row or its file name.
            parts.append(document)
        } else if isTheWindow, let window {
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
        return limit(parts.map(calmCaps).joined(separator: " - "), to: 100)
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
        var note: String?

        if settings.engine == .claude {
            if let key = settings.claudeKey, !key.isEmpty {
                let context = describe(analysis, app: app)
                do {
                    let reply = try await Deadline.run(45, "Naming with Claude") {
                        try await ClaudeNamer.name(picture.image, context: context, model: settings.claudeModel, key: key)
                    }
                    if let cleaned = cleanModelTitle(reply.title, app: app) {
                        title = cleaned
                        engine = "Claude"
                        words = Array((reply.keywords.map { tidy($0) }.filter { !$0.isEmpty } + words).prefix(16))
                    } else {
                        note = "Claude's answer wasn't a usable name."
                    }
                } catch CaptureFailure.timedOut {
                    note = "Claude took too long to answer."
                } catch {
                    note = error.localizedDescription
                }
            } else {
                note = "Claude needs an API key in Settings."
            }
        }
        if title == nil, hasSomethingToSay(analysis), AppleIntelligence.status == .ready {
            let prompt = describe(analysis, app: app)
            do {
                let reply = try await Deadline.run(15, "Apple Intelligence") {
                    try await AppleIntelligence.suggestName(for: prompt)
                }
                if let cleaned = cleanModelTitle(reply, app: app) {
                    title = cleaned
                    engine = "Apple Intelligence"
                } else {
                    note = note ?? "Apple Intelligence's answer wasn't a usable name."
                }
            } catch CaptureFailure.timedOut {
                note = note ?? "Apple Intelligence took too long to answer."
            } catch {
                note = note ?? "Apple Intelligence couldn't name it (\(error.localizedDescription))."
            }
        }
        if title == nil { title = localTitle(analysis) }
        // Nothing to read at all, but it's clearly a window of some app.
        if title == nil, app != nil { title = "Screenshot" }
        guard let title else { return nil }
        return SmartName(title: title, app: app, keywords: words, text: String(analysis.text.prefix(4000)), engine: engine,
                         note: note)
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
        // Only a real heading is worth pointing out; in a table the "biggest" text is just a row.
        if let heading = headline(analysis.lines, strongOnly: true) { parts.append("Heading: \(heading)") }
        if let kind = documentKind(analysis.lines) { parts.append("It calls itself a \(kind).") }
        if let subject = repeatedSubject(analysis.lines, minimum: 4) { parts.append("Name it keeps repeating: \(subject)") }
        let text = analysis.lines.map(\.text).joined(separator: "\n")
        if !text.isEmpty { parts.append("Text in the screenshot, top to bottom:\n\(String(text.prefix(1500)))") }
        if !analysis.labels.isEmpty { parts.append("Things seen in the picture: \(analysis.labels.joined(separator: ", "))") }
        if !analysis.qrCodes.isEmpty { parts.append("QR code: \(analysis.qrCodes[0].prefix(120))") }
        if parts.isEmpty { parts.append("(No text could be read.)") }
        return parts.joined(separator: "\n") + "\n\nName:"
    }

    /// A model's reply as a title, or nil when it isn't one (an apology, an empty line, a paragraph).
    static func cleanModelTitle(_ reply: String, app: String?) -> String? {
        guard var line = modelNameLine(reply) else { return nil }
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
        return limit(calmCaps(line), to: 100)
    }

    /// The name in a model's reply: its "Name:" line when it answered "Kind: / About: / Name:", the two
    /// joined when the name is missing, otherwise its first line.
    static func modelNameLine(_ reply: String) -> String? {
        let lines = reply.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        func value(_ label: String) -> String? {
            for line in lines {
                let plain = line.trimmingCharacters(in: CharacterSet(charactersIn: "*-•# "))
                if plain.lowercased().hasPrefix(label + ":") {
                    let rest = plain.dropFirst(label.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: "* ").union(.whitespaces))
                    return rest.isEmpty ? nil : rest
                }
            }
            return nil
        }
        if let name = value("name") ?? value("file name") ?? value("title") { return name }
        let kind = value("kind"), about = value("about")
        if kind != nil || about != nil {
            return [about, kind].compactMap { $0 }.joined(separator: " ")
        }
        return lines.first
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
        You name screenshot files so they are easy to find later by searching. You get the text read from a \
        screenshot, top to bottom, with the app and window it was taken in. Work out what kind of thing it shows \
        (a price list, an invoice, a chat, an article, a web page, code, a form, a map, a photo, settings...) and \
        what it is about (the product, company, person, place or project it names). Reply with exactly three lines:
        Kind: the kind of thing, in 1 to 3 words
        About: what it is about, in 1 to 5 words taken from the screenshot
        Name: the file name, 3 to 8 words joining the two with the most specific words first, like \
        "Galaxy S25 price list", "Stripe invoice 4821", "Chat with Priya about Goa trip" or \
        "Flight to Mumbai boarding pass". Write it in the language of the screenshot. Don't put the app's name, \
        a date, quotes, emoji, a file extension or a full stop in it.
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

    /// Asks the on-device model for a name; the reply is "Kind: / About: / Name:" lines.
    static func suggestName(for prompt: String) async throws -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            // A new session each time: a session remembers earlier turns, and names shouldn't influence each other.
            let session = LanguageModelSession(instructions: namingInstructions)
            let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 90)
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
        You name screenshot files so they are easy to find later by searching. Look at the screenshot, work out what \
        kind of thing it shows (a price list, an invoice, a chat, an article, code, a form, a map, a photo...) and what \
        it is about (the product, company, person, place or project it names), and reply with:
        title: 3 to 8 words joining the two, most specific words first, like "Galaxy S25 price list", "Stripe invoice \
        4821" or "Chat with Priya about Goa trip", in the language of the screenshot. Use the screenshot's own words \
        for names, products, places and order or invoice numbers. Don't include the app's name, a date, quotes, emoji \
        or a file extension.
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

    /// What happened to the last capture, for Settings.
    struct Report: Equatable {
        var fileName: String
        var title: String?
        var engine: String?
        var seconds: Double
        var note: String?
    }

    /// By the URL each capture was first saved under.
    @Published private(set) var outcomes: [URL: Outcome] = [:]
    @Published private(set) var pending: Set<URL> = []
    @Published private(set) var lastReport: Report?
    private var tasks: [URL: Task<Void, Never>] = [:]
    private var started: [URL: Date] = [:]
    /// Opened in an editor while being named: keeps its name for good.
    private var held: Set<URL> = []
    /// Dragged into another app while being named: the new name waits until the drop is done.
    private var dragged: [URL: Date] = [:]
    private var deferred: [URL: (base: String, name: SmartName, seconds: Double)] = [:]
    /// How long after a drag starts the file keeps its name (the app it's dropped on reads it by then).
    var dragGrace: Double = 8
    /// Replaces the real namer (the self-test uses it to control timing).
    var namer: ((CGImage, CaptureSource, SmartNameSettings) async -> SmartName?)?

    static var isOn: Bool { UserDefaults.standard.bool(forKey: Prefs.smartNames) }

    func resolve(_ url: URL) -> URL { outcomes[url]?.url ?? url }
    func name(for url: URL) -> SmartName? { outcomes[url]?.name }
    func isNaming(_ url: URL) -> Bool { pending.contains(url) }
    /// True while the file may still get a new name (so an editor should wait for it).
    func isSettling(_ url: URL) -> Bool { pending.contains(url) || deferred[url] != nil }

    /// Starts naming a capture that was just stored at `file` (the capture folder, or the history when it
    /// isn't saved). Returns false when smart names are off. `done` gets the file's final URL either way.
    @discardableResult
    func start(image: CGImage, file: URL, savedToFolder: Bool, historyID: UUID?, source: CaptureSource,
               date: Date = Date(), settings: SmartNameSettings? = nil, done: ((URL) -> Void)? = nil) -> Bool {
        let settings = settings ?? SmartNameSettings.current
        guard settings.enabled else { return false }
        pending.insert(file)
        started[file] = Date()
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
        let seconds = Date().timeIntervalSince(started.removeValue(forKey: file) ?? Date())
        let wasHeld = held.remove(file) != nil
        guard let name else {
            dragged[file] = nil
            record(file, name: nil, seconds: seconds, note: "Nothing in it could be read, so it kept its date name.")
            done?(file)
            return
        }
        if FileManager.default.fileExists(atPath: file.path) { SmartNamer.tagForSpotlight(file, name) }
        if let historyID { CaptureHistory.shared.describe(historyID, name: name) }
        outcomes[file] = Outcome(url: file, name: name)
        let base = SmartNamer.fileBase(name, date: date, keepDate: keepDate)
        if !savedToFolder {
            record(file, name: name, seconds: seconds, note: name.note ?? "Kept in Capture History (saving to a folder is off).")
            done?(file)
            return
        }
        if wasHeld {
            dragged[file] = nil
            record(file, name: name, seconds: seconds, note: "It was opened in an editor while being named, so the file kept its date name.")
            done?(file)
            return
        }
        if dragged[file] != nil {
            deferred[file] = (base, name, seconds)
            record(file, name: name, seconds: seconds, note: "Renamed a few seconds after it was dragged into another app.")
            done?(file)
            Task { await self.renameAfterDrop(file) }
            return
        }
        let final = SmartNamer.rename(file, to: base) ?? file
        outcomes[file] = Outcome(url: final, name: name)
        let moved = final == file && file.deletingPathExtension().lastPathComponent != base
        record(final, name: name, seconds: seconds, note: moved ? "The file had moved, so it couldn't be renamed." : name.note)
        done?(final)
    }

    /// Waits until no drag of `file` has started for `dragGrace` seconds, then gives it its new name.
    private func renameAfterDrop(_ file: URL) async {
        while let last = dragged[file] {
            let wait = dragGrace - Date().timeIntervalSince(last)
            if wait <= 0 { break }
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
        applyDeferred(file)
    }

    @discardableResult
    private func applyDeferred(_ file: URL) -> URL {
        dragged[file] = nil
        guard let job = deferred.removeValue(forKey: file) else { return resolve(file) }
        if held.remove(file) != nil { return file }
        let final = SmartNamer.rename(file, to: job.base) ?? file
        outcomes[file] = Outcome(url: final, name: job.name)
        record(final, name: job.name, seconds: job.seconds, note: job.name.note)
        return final
    }

    /// Notes what happened to a capture, for the line in Settings.
    func record(_ url: URL, name: SmartName?, seconds: Double, note: String?) {
        lastReport = Report(fileName: url.lastPathComponent, title: name?.title, engine: name?.engine, seconds: seconds, note: note)
    }

    /// The capture's file once its name is settled: waits up to `wait` seconds, then keeps the current
    /// name so whatever is about to open the file finds it where it is.
    func settled(_ url: URL, wait: Double = 2.5) async -> URL {
        if let task = tasks[url] {
            _ = try? await Deadline.run(wait, "Naming the capture") { await task.value }
            if pending.contains(url) { return hold(url) }
        }
        if deferred[url] != nil {
            // It was dragged a moment ago; the card's buttons only work once the drop is over, but give the
            // other app a moment to read it, then rename it before it opens here.
            if let last = dragged[url] {
                let wait = min(3, 3 - Date().timeIntervalSince(last))
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            }
            return applyDeferred(url)
        }
        return resolve(url)
    }

    /// Keeps the name the file has now (it's being opened while it's named); the title is still kept for search.
    @discardableResult
    func hold(_ url: URL) -> URL {
        if pending.contains(url) || deferred[url] != nil {
            held.insert(url)
            return url
        }
        return resolve(url)
    }

    /// A drag from the card: the file as it is now. While it's being named, the new name waits until the
    /// drop has had time to finish, so the app it's dropped on can still read the file.
    func dragging(_ url: URL) -> URL {
        if pending.contains(url) || deferred[url] != nil {
            dragged[url] = Date()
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
        let begin = Date()
        let source = Self.source(of: url)
        guard let name = await SmartNamer.name(image, source: source, settings: settings) else {
            SmartNames.shared.record(url, name: nil, seconds: Date().timeIntervalSince(begin),
                                     note: "Nothing in it could be read, so it kept its name.")
            return
        }
        let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        guard let renamed = SmartNamer.rename(url, to: SmartNamer.fileBase(name, date: date, keepDate: settings.keepDate)) else { return }
        known.insert(renamed.path)
        SmartNamer.tagForSpotlight(renamed, name)
        SmartNames.shared.record(renamed, name: name, seconds: Date().timeIntervalSince(begin), note: name.note)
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
