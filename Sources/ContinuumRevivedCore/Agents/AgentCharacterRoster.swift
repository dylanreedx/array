import ContinuumRevivedAgentUI
import Foundation
import ImageIO

// Plan: .plans/118-character-rosters/README.md
//
// An image roster: a set of any number of characters drawn from sprite images
// rather than from a text grid. A roster folder holds a small `roster.json`
// (the index: id, title, every character's name and folder) and one folder per
// character with five animated GIFs. Reading the index decodes no image; one
// character's GIFs are decoded only when an agent is assigned it, off the main
// thread, and the result is the same `AgentCharacter` a Duckherd set holds, so
// every surface that draws a character draws a roster's unchanged.
//
// The files are untrusted data: every size is capped per character and per
// file, and a character that breaks a cap is left out of the set, never the set.

/// The format and its caps.
public enum AgentCharacterRoster {
    public static let manifestFileName = "roster.json"
    /// The five animations every character folder holds, as `<name>.gif`.
    public static let animationNames = ["walkR", "walkL", "idleR", "idleL", "sleep"]
    /// The index file's size cap: ~70 bytes a character at the character cap.
    public static let maximumManifestBytes = 2 * 1024 * 1024
    /// Characters in one roster: every Pokémon with room to spare.
    public static let maximumCharacters = 5000
    // Per character, never per set:
    public static let maximumGIFBytes = 512 * 1024
    public static let maximumFramesPerAnimation = 64
    public static let maximumImageSide = 512
    public static let maximumNameLength = 30
    /// Palette letters one character can use before its colours are quantized.
    public static let maximumColours = 400
    /// Frames kept in a work loop: the converter's cap.
    public static let loopFrameCap = 8

    /// What a witness reads: images decoded and characters loaded since launch,
    /// and how many of each happened on the main thread.
    public struct Stats: Equatable, Sendable {
        public var characterLoads = 0
        public var onMainLoads = 0
        public var imagesDecoded = 0
        public var onMainImagesDecoded = 0
    }
    nonisolated(unsafe) private static var counters = Stats()
    private static let counterLock = NSLock()
    public static var stats: Stats {
        counterLock.lock()
        defer { counterLock.unlock() }
        return counters
    }
    static func count(_ change: (inout Stats) -> Void) {
        counterLock.lock()
        change(&counters)
        counterLock.unlock()
    }

    public struct Entry: Equatable, Sendable {
        public let name: String
        /// The character's folder name inside the roster folder.
        public let directory: String
    }

    // MARK: The index

    /// The roster index in `data`, as a set that loads art on demand; `folder`
    /// is where the character folders are. Reads and decodes no image.
    public static func parseIndex(data: Data, folder: URL) -> Result<AgentCharacterTheme, AgentCharacterThemeProblems> {
        func fail(_ message: String) -> Result<AgentCharacterTheme, AgentCharacterThemeProblems> {
            .failure(.init(messages: [message]))
        }
        guard data.count <= maximumManifestBytes else { return fail("roster.json is over 2 MB") }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return fail("roster.json is not a JSON object")
        }
        guard (object["arrayRoster"] as? Int) == 1 else { return fail("\"arrayRoster\": 1 is missing") }
        let id = object["id"] as? String ?? ""
        guard AgentCharacterThemeParser.isThemeID(id), id != AgentCharacterThemeParser.reservedID else {
            return fail("\"id\" must be lowercase letters, digits and dashes, and not \"ducks\"")
        }
        let scale = object["scale"] as? Int ?? 4
        guard scale == 1 || scale == 4 else { return fail("\"scale\" must be 1 or 4") }
        let titleText = (object["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = titleText.isEmpty ? id : String(titleText.prefix(60))
        guard let listed = object["characters"] as? [[String: Any]], !listed.isEmpty else {
            return fail("\"characters\" must list at least one character")
        }
        guard listed.count <= maximumCharacters else { return fail("\"characters\" lists more than \(maximumCharacters)") }
        var entries: [Entry] = []
        var seenNames = Set<String>()
        for item in listed {
            guard let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  let directory = item["dir"] as? String, isSafeDirectory(directory) else {
                return fail("each character needs a \"name\" and a plain folder name in \"dir\"")
            }
            // A name is how a person picks a character, so it must be unique.
            guard seenNames.insert(name.lowercased()).inserted else { continue }
            entries.append(Entry(name: String(name.prefix(maximumNameLength)), directory: directory))
        }
        // Rosters hold characters in the 20 x 12 pt slot every set draws into.
        let width = 20 * scale, height = 12 * scale
        let fingerprint = "roster:\(id):\(scale):\(entries.count):\(data.hashValue)"
        let source = AgentCharacterRosterSource(
            folder: folder, entries: entries, frameWidth: width, frameHeight: height, fingerprint: fingerprint)
        return .success(AgentCharacterTheme(
            id: id, title: title, scale: scale, frameWidth: width, frameHeight: height,
            characterNames: entries.map(\.name), source: source))
    }

    static func isSafeDirectory(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 80 && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\") && !name.contains("\0") && !name.hasPrefix(".")
    }

    // MARK: Import

    public enum ImportOutcome: Equatable, Sendable {
        /// `skipped`: character folders left out, each with its reason.
        case imported(id: String, title: String, characters: Int, skipped: [String])
        case failed(String)
    }

    /// Whether `folder` is a source roster this importer reads: a `roster.json`,
    /// or character folders each holding the five GIFs (the herdr-pokemon layout).
    public static func isRosterSource(_ folder: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: folder.appendingPathComponent(manifestFileName).path) { return true }
        return !characterFolders(in: folder).isEmpty
    }

    /// Sub-folders of `folder` holding all five GIFs, by name.
    public static func characterFolders(in folder: URL) -> [String] {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        return names.filter { name in
            !name.hasPrefix(".") && isSafeDirectory(name)
                && animationNames.allSatisfy { fm.fileExists(atPath: folder.appendingPathComponent(name).appendingPathComponent($0 + ".gif").path) }
        }
    }

    /// `0025-Pikachu` is Pikachu; `0029-Nidoran♀` is Nidoran F.
    public static func displayName(forFolder folder: String) -> String {
        var name = folder
        if let dash = folder.firstIndex(of: "-"), folder[folder.startIndex..<dash].allSatisfy(\.isNumber), dash != folder.startIndex {
            name = String(folder[folder.index(after: dash)...])
        }
        return name.replacingOccurrences(of: "♀", with: " F").replacingOccurrences(of: "♂", with: " M")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Copy a roster source into `directory/<id>/`: the five GIFs of each
    /// character that is within the caps, and a generated `roster.json`. The
    /// source is only read. Image bytes are copied, not decoded.
    public static func importFolder(from source: URL, into directory: URL, id: String? = nil,
                                    title: String? = nil) -> ImportOutcome {
        let fm = FileManager.default
        let rosterID = id ?? sanitizedID(source.lastPathComponent)
        guard AgentCharacterThemeParser.isThemeID(rosterID), rosterID != AgentCharacterThemeParser.reservedID,
              !AgentCharacterBundled.isBuiltIn(rosterID) else {
            return .failed("\"\(rosterID)\" is not a usable set id")
        }
        let folders = characterFolders(in: source)
        guard !folders.isEmpty else { return .failed("no character folders with \(animationNames.joined(separator: ", ")) GIFs") }
        guard folders.count <= maximumCharacters else { return .failed("more than \(maximumCharacters) characters") }
        let target = directory.appendingPathComponent(rosterID, isDirectory: true)
        let staging = directory.appendingPathComponent(".\(rosterID).importing", isDirectory: true)
        do {
            try? fm.removeItem(at: staging)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            var entries: [[String: String]] = []
            var skipped: [String] = []
            var names = Set<String>()
            for folder in folders {
                let from = source.appendingPathComponent(folder, isDirectory: true)
                let sizes = animationNames.map {
                    (try? fm.attributesOfItem(atPath: from.appendingPathComponent($0 + ".gif").path)[.size] as? NSNumber)?.intValue ?? Int.max
                }
                if let big = sizes.first(where: { $0 > maximumGIFBytes }) {
                    skipped.append("\(folder): a GIF is \(big == Int.max ? "unreadable" : "over 512 KB")")
                    continue
                }
                let name = String(displayName(forFolder: folder).prefix(maximumNameLength))
                guard !name.isEmpty, names.insert(name.lowercased()).inserted else {
                    skipped.append("\(folder): name already used")
                    continue
                }
                let to = staging.appendingPathComponent(folder, isDirectory: true)
                try fm.createDirectory(at: to, withIntermediateDirectories: true)
                for animation in animationNames {
                    try fm.copyItem(at: from.appendingPathComponent(animation + ".gif"),
                                    to: to.appendingPathComponent(animation + ".gif"))
                }
                entries.append(["name": name, "dir": folder])
            }
            guard !entries.isEmpty else { try? fm.removeItem(at: staging); return .failed("no character was within the caps") }
            let setTitle = title ?? source.lastPathComponent
            let manifest: [String: Any] = ["arrayRoster": 1, "id": rosterID, "title": setTitle, "scale": 4, "characters": entries]
            let data = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            try data.write(to: staging.appendingPathComponent(manifestFileName), options: .atomic)
            try? fm.removeItem(at: target)
            try fm.moveItem(at: staging, to: target)
            return .imported(id: rosterID, title: setTitle, characters: entries.count, skipped: skipped)
        } catch {
            try? fm.removeItem(at: staging)
            return .failed("Array could not save its copy: \(error.localizedDescription)")
        }
    }

    static func sanitizedID(_ name: String) -> String {
        var out = ""
        for scalar in name.lowercased().unicodeScalars {
            if scalar.isASCII, scalar.properties.numericType != nil || ("a"..."z").contains(scalar) { out.unicodeScalars.append(scalar) }
            else if !out.hasSuffix("-") { out += "-" }
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String(out.prefix(30))
    }
}

// MARK: - Loading one character

/// One roster's characters, decoded on demand into a bounded cache.
public final class AgentCharacterRosterSource: AgentCharacterArtSource, @unchecked Sendable {
    let folder: URL
    let entries: [AgentCharacterRoster.Entry]
    let frameWidth: Int
    let frameHeight: Int
    public let fingerprint: String
    /// Characters kept decoded. A character is ~100 KB of grids; this bounds a
    /// roster's memory however many characters it lists.
    public static let cacheCapacity = 24
    private let lock = NSLock()
    private var cache: [Int: AgentCharacter] = [:]
    private var order: [Int] = []

    init(folder: URL, entries: [AgentCharacterRoster.Entry], frameWidth: Int, frameHeight: Int, fingerprint: String) {
        self.folder = folder
        self.entries = entries
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.fingerprint = fingerprint
    }

    /// Characters currently decoded and held.
    public var residentCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cache.count
    }

    /// The character if it is already decoded; never reads a file.
    public func cachedCharacter(at index: Int) -> AgentCharacter? {
        lock.lock()
        defer { lock.unlock() }
        return cache[index]
    }

    public func loadCharacter(at index: Int) -> AgentCharacter? {
        guard entries.indices.contains(index) else { return nil }
        if let hit = cachedCharacter(at: index) { return hit }
        let onMain = Thread.isMainThread
        AgentCharacterRoster.count { $0.characterLoads += 1; if onMain { $0.onMainLoads += 1 } }
        guard let built = Self.build(entry: entries[index], in: folder, width: frameWidth, height: frameHeight) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        cache[index] = built
        order.removeAll { $0 == index }
        order.append(index)
        while order.count > Self.cacheCapacity { cache[order.removeFirst()] = nil }
        return built
    }

    /// One animation's frames as RGBA, with each frame's delay in ms.
    struct Animation {
        var frames: [[UInt8]]
        var width: Int
        var height: Int
        var delaysMs: [Double]
    }

    static func decode(_ url: URL) -> Animation? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue,
              size > 0, size <= AgentCharacterRoster.maximumGIFBytes,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let total = CGImageSourceGetCount(source)
        guard total > 0, total <= AgentCharacterRoster.maximumFramesPerAnimation else { return nil }
        var frames: [[UInt8]] = []
        var delays: [Double] = []
        var width = 0, height = 0
        let onMain = Thread.isMainThread
        for i in 0..<total {
            guard let image = CGImageSourceCreateImageAtIndex(source, i, nil),
                  image.width > 0, image.height > 0,
                  image.width <= AgentCharacterRoster.maximumImageSide, image.height <= AgentCharacterRoster.maximumImageSide,
                  width == 0 || (image.width == width && image.height == height) else { return nil }
            width = image.width
            height = image.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let drew = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drew else { return nil }
            AgentCharacterRoster.count { $0.imagesDecoded += 1; if onMain { $0.onMainImagesDecoded += 1 } }
            frames.append(bytes)
            let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
            let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let seconds = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            delays.append(seconds > 0 ? seconds * 1000 : 100)
        }
        return Animation(frames: frames, width: width, height: height, delaysMs: delays)
    }

    /// The mapping `convert.py` chose: run = walkR, read/type = idleR, think =
    /// idleL, dabble = walkR, failed/asleep = sleep, feet on the slot's floor,
    /// each animation fit-scaled into the slot.
    static func build(entry: AgentCharacterRoster.Entry, in folder: URL, width: Int, height: Int) -> AgentCharacter? {
        let base = folder.appendingPathComponent(entry.directory, isDirectory: true)
        var anims: [String: Animation] = [:]
        for name in AgentCharacterRoster.animationNames {
            guard let animation = decode(base.appendingPathComponent(name + ".gif")) else { return nil }
            anims[name] = animation
        }
        func opaqueBox(_ a: Animation) -> (x0: Int, y0: Int, x1: Int, y1: Int)? {
            var box: (x0: Int, y0: Int, x1: Int, y1: Int)?
            for frame in a.frames {
                for y in 0..<a.height {
                    for x in 0..<a.width where frame[(y * a.width + x) * 4 + 3] > 127 {
                        if var b = box {
                            b.x0 = min(b.x0, x); b.y0 = min(b.y0, y); b.x1 = max(b.x1, x + 1); b.y1 = max(b.y1, y + 1)
                            box = b
                        } else {
                            box = (x, y, x + 1, y + 1)
                        }
                    }
                }
            }
            return box
        }
        var boxes: [String: (x0: Int, y0: Int, x1: Int, y1: Int)] = [:]
        for (name, a) in anims { boxes[name] = opaqueBox(a) ?? (0, 0, max(1, a.width), max(1, a.height)) }
        var s = 1.0
        for b in boxes.values {
            s = min(s, Double(width) / Double(b.x1 - b.x0), Double(height) / Double(b.y1 - b.y0))
        }

        // Letters are per character; past the cap the colours are quantized.
        let letters: [Character] = (33..<127).compactMap { UnicodeScalar($0) }.map(Character.init)
            .filter { !".\"\\".contains($0) } + (0xC0..<0x250).compactMap { UnicodeScalar($0) }.map(Character.init)
        var colourOf: [UInt32: Character] = [:]
        var colours: [Character: AgentCharacterColour] = [:]
        var quantize = false
        func letter(r: UInt8, g: UInt8, b: UInt8) -> Character {
            var r = r, g = g, b = b
            if quantize { r &= 0xF0; g &= 0xF0; b &= 0xF0 }
            let key = UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
            if let known = colourOf[key] { return known }
            if colourOf.count >= AgentCharacterRoster.maximumColours { quantize = true; return letter(r: r, g: g, b: b) }
            let next = letters[colourOf.count]
            colourOf[key] = next
            colours[next] = AgentCharacterColour(red: r, green: g, blue: b)
            return next
        }
        func grid(_ a: Animation, _ frame: [UInt8], box: (x0: Int, y0: Int, x1: Int, y1: Int)) -> AgentCharacterFrame {
            let left = (Double(width) - Double(box.x1 - box.x0) * s) / 2
            let top = Double(height) - Double(box.y1 - box.y0) * s
            var rows: [String] = []
            rows.reserveCapacity(height)
            for ty in 0..<height {
                var row = String.UnicodeScalarView()
                for tx in 0..<width {
                    let sx = Int((Double(box.x0) + (Double(tx) - left + 0.5) / s).rounded(.down))
                    let sy = Int((Double(box.y0) + (Double(ty) - top + 0.5) / s).rounded(.down))
                    if sx >= 0, sx < a.width, sy >= 0, sy < a.height {
                        let at = (sy * a.width + sx) * 4
                        let alpha = Int(frame[at + 3])
                        if alpha > 127 {
                            // The context is premultiplied: undo it for the colour.
                            func straight(_ v: UInt8) -> UInt8 { UInt8(min(255, Int(v) * 255 / alpha)) }
                            row.append(letter(r: straight(frame[at]), g: straight(frame[at + 1]), b: straight(frame[at + 2])).unicodeScalars.first!)
                            continue
                        }
                    }
                    row.append(".")
                }
                rows.append(String(row))
            }
            return rows
        }
        func grids(_ name: String) -> [AgentCharacterFrame] {
            guard let a = anims[name], let box = boxes[name] else { return [] }
            return a.frames.map { grid(a, $0, box: box) }
        }
        func ms(_ name: String) -> Double {
            guard let d = anims[name]?.delaysMs, !d.isEmpty else { return 100 }
            return max(50, min(5000, (d.reduce(0, +) / Double(d.count)).rounded()))
        }
        func thin(_ frames: [AgentCharacterFrame], to n: Int) -> (frames: [AgentCharacterFrame], step: Int) {
            let step = max(1, Int((Double(frames.count) / Double(n)).rounded(.up)))
            return (stride(from: 0, to: frames.count, by: step).map { frames[$0] }, step)
        }
        func loop(_ name: String, speed: Double = 1) -> AgentCharacter.Loop {
            let all = grids(name)
            let (frames, step) = thin(all, to: AgentCharacterRoster.loopFrameCap)
            return AgentCharacter.Loop(frameMs: max(50, min(5000, (ms(name) * Double(step) * speed).rounded())), frames: frames)
        }
        let walkR = grids("walkR"), walkL = grids("walkL"), idleR = grids("idleR"), idleL = grids("idleL"), sleep = grids("sleep")
        guard let doneFrame = idleR.first, let failedFrame = sleep.first else { return nil }
        return AgentCharacter(
            name: entry.name, names: [],
            colours: colours,
            loops: [.dabble: loop("walkR"), .read: loop("idleR"), .type: loop("idleR"), .run: loop("walkR", speed: 0.6),
                    .think: loop("idleL")],
            done: doneFrame, failed: failedFrame,
            clips: [.cheer: thin(walkR, to: 4).frames, .droop: thin(sleep, to: 2).frames, .asleep: thin(sleep, to: 4).frames,
                    .idle: thin(idleR, to: 4).frames, .idleMove: thin(walkL, to: 4).frames,
                    .flinch: Array(idleL.prefix(2)), .wave: thin(idleR, to: 2).frames, .noticed: thin(idleL, to: 2).frames])
    }
}
