import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Plan: .plans/118-character-rosters/README.md
//
// `--agent-character-roster-check`: a 1,025-character image roster is ONE set whose
// index costs no image decode, whose art loads one character at a time off the
// main thread into a bounded cache, whose import keeps every cap per character,
// and whose arrival leaves Duckherd files read exactly as before.
func runAgentCharacterRosterChecks() {
    func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL agent character roster: \(message)\n", stderr)
            exit(1)
        }
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("array-roster-check-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let source = root.appendingPathComponent("monsters", isDirectory: true)
    let library = root.appendingPathComponent("characters", isDirectory: true)
    try? fm.createDirectory(at: source, withIntermediateDirectories: true)
    try? fm.createDirectory(at: library, withIntermediateDirectories: true)

    // A sprite GIF: `frames` frames of a coloured block `size` wide on a clear
    // `w` x `h` canvas (feet at the bottom edge).
    func gif(w: Int, h: Int, block: Int, colour: (UInt8, UInt8, UInt8), frames: Int = 3) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, frames, nil)!
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for f in 0..<frames {
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            for y in (h - block)..<h {
                for x in (4 + f)..<(4 + f + block) {
                    let at = (y * w + x) * 4
                    bytes[at] = colour.0; bytes[at + 1] = colour.1; bytes[at + 2] = colour.2; bytes[at + 3] = 255
                }
            }
            let image = bytes.withUnsafeMutableBytes { buffer in
                CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
            }
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary)
        }
        expect(CGImageDestinationFinalize(destination), "fixture GIF writes")
        return data as Data
    }
    let walk = gif(w: 40, h: 40, block: 24, colour: (200, 40, 40))
    let idle = gif(w: 32, h: 40, block: 20, colour: (40, 160, 60))
    let sleep = gif(w: 24, h: 24, block: 14, colour: (60, 60, 200))
    let total = 1025
    for n in 1...total {
        let folder = source.appendingPathComponent(String(format: "%04d-Mon%04d", n, n), isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, bytes) in [("walkR", walk), ("walkL", walk), ("idleR", idle), ("idleL", idle), ("sleep", sleep)] {
            try? bytes.write(to: folder.appendingPathComponent(name + ".gif"))
        }
    }

    // 1. The folder as it comes imports as ONE set of every character.
    expect(AgentCharacterRoster.isRosterSource(source), "the folder reads as a roster source")
    let imported = AgentCharacterImports.importAll(from: source, into: library)
    guard imported.count == 1, case let .imported(theme, _) = imported[0] else {
        expect(false, "one import result for the folder: \(imported)")
        return
    }
    expect(theme.id == "monsters" && theme.characterCount == total && theme.isLazy,
           "one lazy set of \(total): \(theme.id) \(theme.characterCount) lazy \(theme.isLazy)")
    expect(theme.characterNames.first == "Mon0001" && theme.characterNames.last == "Mon1025", "names in folder order")

    // 2. Listing the library reads the index and decodes no image; a second scan
    // reads nothing at all.
    let before = AgentCharacterRoster.stats
    let scan = AgentCharacterImports.scan(library)
    let sets = AgentCharacterImports.list(in: library)
    expect(scan.count == 1 && sets.count == 1 && sets[0].characterCount == total, "the library lists one set of \(total)")
    expect(AgentCharacterRoster.stats == before, "listing decoded no art: \(before) -> \(AgentCharacterRoster.stats)")
    let listedSource = sets[0].artSource as? AgentCharacterRosterSource
    expect(listedSource?.residentCount == 0, "after loading the index, 0 characters are decoded: \(listedSource?.residentCount ?? -1)")
    let reads = AgentCharacterImports.filesRead
    _ = AgentCharacterImports.scan(library)
    expect(AgentCharacterImports.filesRead == reads, "an unchanged folder is not read again")

    // 3. Assigning one character loads exactly that one, off the main thread.
    expect(Thread.isMainThread, "the check itself runs on the main thread")
    let sem = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var loaded: AgentCharacter?
    let set = sets[0]
    DispatchQueue.global().async {
        loaded = set.character(at: 24)
        sem.signal()
    }
    sem.wait()
    let afterOne = AgentCharacterRoster.stats
    expect(afterOne.characterLoads == before.characterLoads + 1, "one character loaded: \(afterOne)")
    expect(afterOne.imagesDecoded - before.imagesDecoded == 15, "its 5 GIFs x 3 frames decoded, no others: \(afterOne.imagesDecoded - before.imagesDecoded)")
    expect(afterOne.onMainLoads == 0 && afterOne.onMainImagesDecoded == 0, "nothing decoded on the main thread: \(afterOne)")
    guard let art = loaded else { expect(false, "character 24 loads"); return }
    expect(art.name == "Mon0025", "character 24 is Mon0025, got \(art.name)")
    for loop in AgentCharacterLoop.allCases {
        expect(!art.frames(of: loop).isEmpty && art.frames(of: loop).allSatisfy { $0.count == set.frameHeight && $0.allSatisfy { $0.unicodeScalars.count == set.frameWidth } },
               "\(loop) frames are \(set.frameWidth) x \(set.frameHeight) grids")
    }
    let rows = art.done
    let inked = rows.enumerated().filter { $0.element.contains { $0 != "." } }.map(\.offset)
    expect(inked.last == set.frameHeight - 1, "feet sit on the slot floor (last inked row \(String(describing: inked.last)))")
    expect(!art.colours.isEmpty, "the character carries its own palette")
    // The cached path costs nothing more.
    _ = set.residentCharacter(at: 24)
    expect(AgentCharacterRoster.stats.characterLoads == afterOne.characterLoads, "a resident character is not decoded again")
    // A held set answers the same API without a source.
    expect(set.residentCharacter(at: 25) == nil, "an unloaded roster character has no resident art")

    // 3b. Every character is assignable by name, and N agents decode N characters.
    for (index, name) in set.characterNames.enumerated() {
        guard AgentCharacterAssignment.resolve(agentID: UUID(), name: name.uppercased(), role: nil, theme: set)
            == AgentCharacterAssignment(kind: .helper, index: index) else {
            expect(false, "\(name) is assignable by name to index \(index)")
            return
        }
    }
    expect(AgentCharacterRoster.stats.characterLoads == afterOne.characterLoads, "resolving every name decoded nothing")
    let picks = [0, 1, 512, 963, 1000, total - 1]
    DispatchQueue.global().async {
        for index in picks { _ = set.character(at: index) }
        sem.signal()
    }
    sem.wait()
    let afterAgents = AgentCharacterRoster.stats
    expect(afterAgents.characterLoads - afterOne.characterLoads == picks.count,
           "\(picks.count) agents decoded \(picks.count) characters: \(afterAgents.characterLoads - afterOne.characterLoads)")
    expect((set.artSource as? AgentCharacterRosterSource)?.residentCount == picks.count + 1,
           "resident = the characters agents use (\(picks.count) + Mon0025)")
    // The surfaces that list names stay small: the tile menu groups by letter,
    // and agent.update's refusal describes the set rather than dumping it.
    let groups = AgentCharacterMenuGroups.groups(set.characterNames)
    expect(groups.flatMap(\.indices).sorted() == Array(0..<total) && groups.allSatisfy { $0.title != nil },
           "the menu groups cover every character once")
    let refusal = AgentCharacterCopy.unknownCharacterMessage(wanted: "mon09", names: set.characterNames)
    expect(refusal.count < 600 && refusal.contains("\(total) icons") && refusal.contains("Mon0901") && !refusal.contains("Mon0001"),
           "the agent.update refusal names the count and the close matches: \(refusal)")
    let small = AgentCharacterCopy.unknownCharacterMessage(wanted: "x", names: ["A", "B"])
    expect(small.hasSuffix("Allowed: A, B."), "a small set still lists every name: \(small)")
    expect(AgentCharacterMenuGroups.groups(["B", "A"]).map { [$0.title ?? "flat"] + $0.indices.map(String.init) } == [["flat", "0", "1"]], "a small set's menu is flat, in order")

    // 4. Memory stays bounded however many characters are used.
    DispatchQueue.global().async {
        for index in 0..<total { _ = set.character(at: index) }
        sem.signal()
    }
    sem.wait()
    let resident = (set.artSource as? AgentCharacterRosterSource)?.residentCount ?? -1
    expect(resident > 0 && resident <= AgentCharacterRosterSource.cacheCapacity,
           "after loading all \(total), at most \(AgentCharacterRosterSource.cacheCapacity) stay resident, got \(resident)")
    expect(AgentCharacterRoster.stats.onMainLoads == 0, "still nothing loaded on the main thread")

    // 5. Caps are per character: one bad character leaves itself out, never the set.
    let capSource = root.appendingPathComponent("capped", isDirectory: true)
    for (name, bytes) in [("0001-Ok", walk), ("0002-Huge", Data(count: AgentCharacterRoster.maximumGIFBytes + 1)), ("0003-Fine", walk)] {
        let folder = capSource.appendingPathComponent(name, isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for animation in AgentCharacterRoster.animationNames { try? bytes.write(to: folder.appendingPathComponent(animation + ".gif")) }
    }
    let capped = AgentCharacterRoster.importFolder(from: capSource, into: library, id: "capped")
    guard case let .imported(_, _, count, skipped) = capped else { expect(false, "capped import: \(capped)"); return }
    expect(count == 2 && skipped.count == 1 && skipped[0].hasPrefix("0002-Huge"), "the oversized character alone is skipped: \(count) \(skipped)")
    // An image that is too big decodes to nothing (the character fails, the set stands).
    let wide = capSource.appendingPathComponent("0004-Wide", isDirectory: true)
    try? fm.createDirectory(at: wide, withIntermediateDirectories: true)
    for animation in AgentCharacterRoster.animationNames {
        try? gif(w: AgentCharacterRoster.maximumImageSide + 8, h: 16, block: 8, colour: (1, 2, 3), frames: 1).write(to: wide.appendingPathComponent(animation + ".gif"))
    }
    _ = AgentCharacterRoster.importFolder(from: capSource, into: library, id: "capped")
    guard let cappedSet = AgentCharacterImports.list(in: library).first(where: { $0.id == "capped" }) else { expect(false, "capped set lists"); return }
    expect(cappedSet.characterCount == 3 && cappedSet.character(at: 0) != nil && cappedSet.character(at: 2) == nil,
           "an over-large image fails its character only")

    // 6. The index is untrusted too.
    func index(_ object: [String: Any]) -> Bool {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        if case .success = AgentCharacterRoster.parseIndex(data: data, folder: root) { return true }
        return false
    }
    let good: [String: Any] = ["arrayRoster": 1, "id": "ok-set", "title": "Ok", "characters": [["name": "A", "dir": "a"]]]
    expect(index(good), "a minimal index is valid")
    var traversal = good; traversal["characters"] = [["name": "A", "dir": "../outside"]]
    expect(!index(traversal), "a path out of the roster folder is refused")
    var reserved = good; reserved["id"] = "ducks"
    expect(!index(reserved), "the reserved id is refused")
    var tooMany = good; tooMany["characters"] = (0...AgentCharacterRoster.maximumCharacters).map { ["name": "N\($0)", "dir": "d\($0)"] }
    expect(!index(tooMany), "more than \(AgentCharacterRoster.maximumCharacters) characters is refused")

    // 7. Duckherd files are judged as before, and an unchanged one is not re-read.
    let corpus = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/agent-character-themes")
    let duck = library.appendingPathComponent("pond.theme.json")
    try? fm.copyItem(at: corpus.appendingPathComponent("good-pond.theme.json"), to: duck)
    let bad = library.appendingPathComponent("short.theme.json")
    try? fm.copyItem(at: corpus.appendingPathComponent("bad-short-row.theme.json"), to: bad)
    let mixed = AgentCharacterImports.scan(library)
    let verdicts = Dictionary(mixed.map { ($0.url.lastPathComponent, $0.result) }, uniquingKeysWith: { first, _ in first })
    if case let .success(pond)? = verdicts["pond.theme.json"] {
        expect(!pond.isLazy && pond.characterCount == pond.characters.count && pond.characterNames == pond.characters.map(\.name),
               "a Duckherd set holds its art behind the same index API")
    } else { expect(false, "good-pond still parses") }
    if case .failure? = verdicts["short.theme.json"] {} else { expect(false, "bad-short-row is still refused") }
    let mixedReads = AgentCharacterImports.filesRead
    _ = AgentCharacterImports.scan(library)
    expect(AgentCharacterImports.filesRead == mixedReads, "an unchanged Duckherd folder is not re-read")
    try? "{}".write(to: duck, atomically: true, encoding: .utf8)
    _ = AgentCharacterImports.scan(library)
    expect(AgentCharacterImports.filesRead == mixedReads + 1, "only the file that changed is read again")

    // 8. Removing the set removes its folder.
    AgentCharacterImports.remove(id: "monsters", from: library)
    expect(!fm.fileExists(atPath: library.appendingPathComponent("monsters").path), "removing a roster removes its folder")
    print("agent character roster checks passed")
}
