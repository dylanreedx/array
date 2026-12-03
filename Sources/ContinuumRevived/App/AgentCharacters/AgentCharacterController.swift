import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

// Plan: .plans/110-agent-characters/README.md
/// One character's atlas as an image every sprite of that character shares.
///
/// A class so a sprite can tell "the same picture" by identity: the render server
/// uploads one `CGImage` once, however many layers point at it. Immutable, so a
/// picture built off the main thread can be handed to a view.
final class AgentCharacterSpriteAtlas: @unchecked Sendable {
    let atlas: AgentCharacterAtlas
    let image: CGImage
    /// Seconds per frame of each loop, at the theme's own pace, never faster than 12 fps.
    let loopFrameDuration: [AgentCharacterLoop: CFTimeInterval]

    /// A lazy set's character is DECODED here, so call this off the main thread
    /// for one (the controller's `atlas(theme:)` never calls it on the main
    /// thread for a lazy set; it goes through `loadAtlas`).
    convenience init?(theme: AgentCharacterTheme, character: Int, appearance: AgentCharacterAtlas.Appearance) {
        guard let art = theme.character(at: character) else { return nil }
        self.init(atlas: AgentCharacterAtlas(theme: theme, art: art, appearance: appearance), art: art)
    }

    init?(atlas: AgentCharacterAtlas, art: AgentCharacter) {
        let data = Data(atlas.pixels) as CFData
        guard let provider = CGDataProvider(data: data),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                width: atlas.width, height: atlas.height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: atlas.width * 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        self.atlas = atlas
        self.image = image
        var durations: [AgentCharacterLoop: CFTimeInterval] = [:]
        let loops = art.loops
        for loop in AgentCharacterLoop.allCases {
            durations[loop] = max(Self.minimumFrameDuration, (loops[loop]?.frameMs ?? 300) / 1000)
        }
        loopFrameDuration = durations
        (inkRect, typicalInkSide, bodyCentre) = Self.measureInk(atlas)
    }

    /// One held pose at the atlas's native resolution.
    @MainActor
    func stillImage(_ still: AgentCharacterStill) -> NSImage? {
        let frame = atlas.frames[atlas.frameIndex(of: still)]
        let bounds = CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
        guard let cropped = image.cropping(to: bounds) else { return nil }
        return NSImage(cgImage: cropped, size: bounds.size)
    }

    /// 12 fps: the fastest any character steps (plan 110 §5.2 rule 6).
    static let minimumFrameDuration: CFTimeInterval = 1.0 / 12

    /// Where the character actually is inside its frame: the union of every
    /// frame's opaque pixels, frame-relative, origin top-left, in atlas pixels.
    let inkRect: CGRect
    /// The size a character reads at: the median, over every frame, of that
    /// frame's longest opaque side, in atlas pixels. Frames carry wide motion
    /// margins (a run spans the whole frame, a resting pose a third of it), so
    /// fitting the frame, or the union of every frame, shrinks the art to a speck.
    let typicalInkSide: CGFloat
    /// Where the character's body is: the median, over every frame, of that
    /// frame's ink centre, frame-relative, in atlas pixels. A tile icon centres
    /// this on its plate, so motion frames are cropped round the body rather
    /// than the union of every pose.
    let bodyCentre: CGPoint

    /// One pass over the atlas, once per atlas. Ink is what reads as the
    /// character: at least half opaque, so a faint shadow or outline never
    /// makes the art seem wider than it looks.
    private static func measureInk(_ atlas: AgentCharacterAtlas) -> (CGRect, CGFloat, CGPoint) {
        var union = (minX: Int.max, minY: Int.max, maxX: -1, maxY: -1)
        var sides: [Int] = []
        var centresX: [CGFloat] = [], centresY: [CGFloat] = []
        for frame in atlas.frames {
            var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
            for y in 0..<frame.height {
                let row = (frame.y + y) * atlas.width
                for x in 0..<frame.width where atlas.pixels[(row + frame.x + x) * 4 + 3] > 127 {
                    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                }
            }
            guard maxX >= minX else { continue }
            sides.append(max(maxX - minX + 1, maxY - minY + 1))
            centresX.append(CGFloat(minX + maxX + 1) / 2)
            centresY.append(CGFloat(minY + maxY + 1) / 2)
            union = (min(union.minX, minX), min(union.minY, minY), max(union.maxX, maxX), max(union.maxY, maxY))
        }
        let frameSide = CGFloat(max(atlas.frameWidth, atlas.frameHeight))
        guard union.maxX >= union.minX, !sides.isEmpty else {
            return (CGRect(x: 0, y: 0, width: atlas.frameWidth, height: atlas.frameHeight), frameSide,
                    CGPoint(x: CGFloat(atlas.frameWidth) / 2, y: CGFloat(atlas.frameHeight) / 2))
        }
        let rect = CGRect(x: union.minX, y: union.minY, width: union.maxX - union.minX + 1, height: union.maxY - union.minY + 1)
        let body = CGPoint(x: centresX.sorted()[centresX.count / 2], y: centresY.sorted()[centresY.count / 2])
        return (rect, CGFloat(sides.sorted()[sides.count / 2]), body)
    }
}

/// A surface whose character may change with time alone.
@MainActor
protocol AgentCharacterRevisiting: AnyObject {
    func revisitCharacter(now: Date)
}

/// The app's one owner of agent characters: whether they show, which set, how
/// they move, and each character's atlas, built once and shared.
@MainActor
final class AgentCharacterController {
    static let shared = AgentCharacterController()
    /// Posted when characters turn on or off, the set changes, or motion changes.
    /// Surfaces re-apply their sprites; nothing per frame listens.
    static let didChangeNotification = Notification.Name("array.agentCharacters.changed")

    private(set) var defaults: UserDefaults = .standard
    private(set) var isEnabled = false
    private(set) var motion = AgentCharacterConfig.defaultMotion
    private(set) var size = AgentCharacterConfig.defaultSize
    /// How a tile draws its agent's icon bubble (Settings › Agent Icons › Tile bubble).
    private(set) var bubbleStyle = AgentCharacterConfig.defaultBubbleStyle
    /// How big the hanging icon plate is (Settings › Agent Icons › Tile icon size).
    private(set) var iconScale = AgentCharacterConfig.defaultIconScale
    /// The sidebar's active style: a working bubble borrows its light.
    private(set) var workingStyle = SidebarActiveIndicatorStyle.fallback
    /// How much a character's line grows: the size's factor while characters
    /// show, else 1 (off never makes a row or a bar taller).
    var layoutFactor: CGFloat { isEnabled ? CGFloat(size.factor) : 1 }
    private(set) var theme: AgentCharacterTheme?
    /// Where imported sets are copied (`<app support>/characters`). Injected by checks.
    /// The user themes folder: imported copies and the sets agents write. Watched
    /// while characters are adopted; a change re-reads it and the canvas and the
    /// sidebar redraw with no relaunch.
    var importsDirectory: URL = WorkspaceStore.defaultApplicationSupportDirectory()
        .appendingPathComponent("characters", isDirectory: true) {
        didSet { if importsDirectory != oldValue { rescanUserThemes(); if stream != nil { watchUserThemes() } } }
    }
    /// Posted after the user themes folder was re-read (a set added, edited,
    /// broken or removed). Settings listens; sprites follow `didChangeNotification`.
    static let userThemesDidChangeNotification = Notification.Name("array.agentCharacters.userThemesChanged")
    /// Each file in the folder and what it parsed to, as of the last scan.
    private(set) var userThemeFiles: [AgentCharacterImports.UserThemeFile] = []
    /// Every set the folder has ever parsed in this run, by id: a file an agent is
    /// part-way through rewriting keeps showing its last good version.
    private var lastGoodUserThemes: [String: AgentCharacterTheme] = [:]
    /// Files in the folder that are not valid themes right now, with their problems.
    var userThemeProblems: [(file: URL, problems: [String])] {
        userThemeFiles.compactMap { file in
            if case let .failure(problems) = file.result { return (file.url, problems.messages) }
            return nil
        }
    }
    /// The file a user set `id` was read from (`<id>/theme.json` or `*.theme.json`),
    /// whose folder holds the set's sounds. nil for the built-in set.
    func userThemeFileURL(id: String) -> URL? {
        userThemeFiles.first { file in
            if case let .success(theme) = file.result { return theme.id == id }
            return lastGoodFileIDs[file.url] == id
        }?.url
    }
    /// The user sets that show: the valid ones, plus last-good versions of broken ones.
    var userThemes: [AgentCharacterTheme] { lastGoodUserThemes.values.sorted { $0.title < $1.title } }
    private var stream: FSEventStreamRef?
    private(set) var userThemeRescans = 0
    /// The system's Reduce Motion, injectable so a check can drive both branches.
    var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// Whether a window's characters may move: on the active space, not fully
    /// covered, and the app not hidden. Injectable because an offscreen check
    /// window is never `.visible`.
    var windowIsVisible: (NSWindow) -> Bool = { window in
        window.occlusionState.contains(.visible) && !NSApp.isHidden
    }
    /// Posted when a window's occlusion or the app's hidden state changes:
    /// surfaces re-check whether their sprites may move. Never per frame.
    static let visibilityDidChangeNotification = Notification.Name("array.agentCharacters.visibility")

    private struct AtlasKey: Hashable {
        let themeID: String
        let character: Int
        let appearance: AgentCharacterAtlas.Appearance
    }
    private var atlases: [AtlasKey: AgentCharacterSpriteAtlas] = [:]
    private var observers: [NSObjectProtocol] = []
    /// How many atlases have been built: a witness that sprites share them.
    private(set) var atlasBuilds = 0

    /// Read the settings and keep following them.
    func adopt(defaults: UserDefaults) {
        self.defaults = defaults
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = [AgentCharacterConfig.enabledKey, AgentCharacterConfig.motionKey, AgentCharacterConfig.themeKey,
                     AgentCharacterConfig.sizeKey, AgentCharacterConfig.bubbleStyleKey, AgentCharacterConfig.iconScaleKey,
                     SidebarActiveIndicatorStyle.defaultsKey].map { key in
            NotificationCenter.default.addObserver(
                forName: SettingChangeEvent.name(for: SettingID(rawValue: key)), object: nil, queue: .main
            ) { _ in MainActor.assumeIsolated { AgentCharacterController.shared.reload() } }
        }
        for name in [NSWindow.didChangeOcclusionStateNotification, NSApplication.didHideNotification,
                     NSApplication.didUnhideNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    guard AgentCharacterController.shared.isEnabled else { return }
                    NotificationCenter.default.post(name: AgentCharacterController.visibilityDidChangeNotification, object: nil)
                }
            })
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { AgentCharacterController.shared.reload(force: true) } })
        rescanUserThemes()
        watchUserThemes()
        reload(force: true)
    }

    /// Re-read the user themes folder. A set that parses replaces its last good
    /// version; one that does not keeps it, and its file's problems are listed.
    func rescanUserThemes() {
        applyScan(AgentCharacterImports.scan(importsDirectory))
    }

    private func applyScan(_ files: [AgentCharacterImports.UserThemeFile]) {
        userThemeRescans += 1
        var next: [String: AgentCharacterTheme] = [:]
        var byFile: [URL: String] = [:]
        for file in files {
            switch file.result {
            case let .success(theme):
                // One set per id; a built-in id is never shadowed.
                guard !AgentCharacterBundled.isBuiltIn(theme.id), next[theme.id] == nil else { continue }
                next[theme.id] = theme
                byFile[file.url] = theme.id
            case .failure:
                // Mid-edit or broken: the set this file last parsed to keeps showing.
                if let id = lastGoodFileIDs[file.url], next[id] == nil, let kept = lastGoodUserThemes[id] {
                    next[id] = kept
                    byFile[file.url] = id
                }
            }
        }
        lastGoodUserThemes = next
        lastGoodFileIDs = byFile
        userThemeFiles = files
        NotificationCenter.default.post(name: Self.userThemesDidChangeNotification, object: self)
    }
    private var lastGoodFileIDs: [URL: String] = [:]

    /// One FSEvents stream on the folder: file-level events, coalesced by the
    /// stream for 0.2 s. Nothing runs while the folder is quiet.
    private func watchUserThemes() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        try? FileManager.default.createDirectory(at: importsDirectory, withIntermediateDirectories: true)
        var context = FSEventStreamContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, _, _, _, _, _ in
            // Delivered on the main queue (below).
            MainActor.assumeIsolated {
                // A theme file changed on disk: the rescan waits out a camera gesture.
                if !FrameGovernor.shared.deferKeyed("character-themes-on-disk", {
                    AgentCharacterController.shared.userThemesChangedOnDisk()
                }) { AgentCharacterController.shared.userThemesChangedOnDisk() }
            }
        }
        guard let created = FSEventStreamCreate(
            nil, callback, &context, [importsDirectory.resolvingSymlinksInPath().path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)) else { return }
        FSEventStreamSetDispatchQueue(created, .main)
        FSEventStreamStart(created)
        stream = created
    }

    private var scanGeneration = 0

    /// `userThemesChangedOnDisk()` on the calling thread, for checks that read the result at once.
    func userThemesChangedOnDiskNow() {
        rescanUserThemes()
        reload()
    }

    /// The folder changed: read what changed OFF the main thread (a Duckherd file
    /// is parsed whole, a roster's index is small, an unchanged file is not read
    /// at all), then apply the result here. Only the latest scan lands.
    func userThemesChangedOnDisk() {
        scanGeneration += 1
        let generation = scanGeneration
        let directory = importsDirectory
        Task { @MainActor in
            let files = await Task.detached(priority: .utility) { AgentCharacterImports.scan(directory) }.value
            guard generation == self.scanGeneration, directory == self.importsDirectory else { return }
            self.applyScan(files)
            self.reload()
        }
    }

    /// Re-read the settings; post a change only when something a sprite shows changed.
    func reload(force: Bool = false) {
        let enabled = AgentCharacterConfig.isEnabled(defaults)
        let motion = AgentCharacterConfig.motion(defaults)
        let size = AgentCharacterConfig.size(defaults)
        let bubbleStyle = AgentCharacterConfig.bubbleStyle(defaults)
        let iconScale = AgentCharacterConfig.iconScale(defaults)
        let workingStyle = SidebarActiveIndicatorStyle.resolve(in: defaults)
        let selected = defaults.string(forKey: AgentCharacterConfig.themeKey)
        // Off means nothing resident: no theme, no atlases.
        let theme = enabled ? resolveTheme(id: selected) : nil
        // A set edited in place keeps its id: compare what it draws, not its name.
        let changed = force || enabled != isEnabled || motion != self.motion || size != self.size || theme != self.theme
            || bubbleStyle != self.bubbleStyle || iconScale != self.iconScale || workingStyle != self.workingStyle
        if theme != self.theme || theme == nil { atlases.removeAll() }
        isEnabled = enabled
        self.motion = motion
        self.size = size
        self.bubbleStyle = bubbleStyle
        self.iconScale = iconScale
        self.workingStyle = workingStyle
        if theme != self.theme { leadSet = theme?.leadSet }
        self.theme = theme
        if changed { NotificationCenter.default.post(name: Self.didChangeNotification, object: self) }
    }

    /// The selected set: a built-in one by id, an imported one by id, else the
    /// built-in ducks.
    private func resolveTheme(id: String?) -> AgentCharacterTheme? {
        if let id, AgentCharacterBundled.isBuiltIn(id) {
            return AgentCharacterBundled.theme(id: id) ?? AgentCharacterBundled.theme()
        }
        if let id {
            // Selected the moment it was imported: the watcher may not have
            // reported the file yet, so read the folder now.
            if lastGoodUserThemes[id] == nil { rescanUserThemes() }
            if let user = lastGoodUserThemes[id] { return user }
        }
        return AgentCharacterBundled.theme()
    }

    /// Whether characters may move now: the motion setting and the system's Reduce Motion.
    var allowsMotion: Bool { motion == .working && !reduceMotion() }

    /// Where in its loop `agentID`'s character is (0..<1).
    func phase(for agentID: UUID) -> Double { AgentCharacterConfig.phase(for: agentID) }

    // MARK: Leads and packs (plan 110 › lead)

    /// The shown set's lead art as a drawable set (one character per power level).
    private(set) var leadSet: AgentCharacterTheme?
    /// Who leads and who helps, as the host's records say. Written by the
    /// supervisor when its records' shape changes; never per event.
    private(set) var packs: [UUID: AgentCharacterPacks.Role] = [:]
    /// A guest's characters for agents another Mac hosts: the host's facts, drawn
    /// as given (they already include the host's manual picks and packs).
    private(set) var shippedAssignments: [UUID: AgentCharacterAssignment] = [:]

    private var automaticRootIndices: [UUID: Int] = [:]

    func setPacks(_ roles: [UUID: AgentCharacterPacks.Role], automaticIndices: [UUID: Int] = [:]) {
        guard roles != packs || automaticIndices != automaticRootIndices else { return }
        packs = roles
        automaticRootIndices = automaticIndices
        if isEnabled { NotificationCenter.default.post(name: Self.didChangeNotification, object: self) }
    }

    /// Guest side: adopt the host's character for `agentID`, or nil to forget it.
    func adoptShippedAssignment(_ assignment: AgentCharacterAssignment?, for agentID: UUID) {
        guard shippedAssignments[agentID] != assignment else { return }
        shippedAssignments[agentID] = assignment
        if isEnabled { NotificationCenter.default.post(name: Self.didChangeNotification, object: self) }
    }

    /// The single source of which character `agentID` draws in the shown set:
    /// a shipped host fact, else the host rule over `name` (the agent's manual
    /// pick) and its pack role. Host code ships exactly this value.
    func assignment(for agentID: UUID, name: String? = nil) -> AgentCharacterAssignment? {
        guard let theme else { return nil }
        if let shipped = shippedAssignments[agentID] {
            let count = shipped.kind == .lead ? (leadSet?.characterCount ?? 0) : theme.characterCount
            if shipped.index >= 0, shipped.index < count { return shipped }
        }
        let hasManualPick = name.flatMap { Self.index(of: $0, in: theme) } != nil
        if !hasManualPick, let index = automaticRootIndices[agentID], theme.characterCount > 0 {
            return .init(kind: .helper, index: index % theme.characterCount)
        }
        if !theme.hasLead, !hasManualPick,
           case let .helper(slot, lead, leadName)? = packs[agentID],
           let leadAssignment = assignment(for: lead, name: leadName) {
            return .init(kind: .helper, index: (leadAssignment.index + 1 + slot) % theme.characterCount)
        }
        return AgentCharacterAssignment.resolve(agentID: agentID, name: name, role: packs[agentID], theme: theme)
    }

    /// `agentID`'s helper character in the shown set: its assignment's, or for a
    /// lead drawing lead art, the character it draws when it is not leading.
    func characterIndex(for agentID: UUID, name: String? = nil) -> Int? {
        guard let theme, let assignment = assignment(for: agentID, name: name) else { return nil }
        if assignment.kind == .helper { return assignment.index }
        return AgentCharacterAssignment.resolve(agentID: agentID, name: name, role: nil, theme: theme)?.index
    }

    static func index(of name: String, in theme: AgentCharacterTheme) -> Int? {
        theme.characterNames.firstIndex { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// The selected set, whether or not characters are showing: what a per-agent
    /// pick is chosen from and validated against.
    var selectedTheme: AgentCharacterTheme? { theme ?? resolveTheme(id: defaults.string(forKey: AgentCharacterConfig.themeKey)) }

    /// The shared atlas for `agentID`'s character in `appearance`; nil when off.
    func atlas(for agentID: UUID, appearance: AgentCharacterAtlas.Appearance, name: String? = nil) -> AgentCharacterSpriteAtlas? {
        guard isEnabled, let theme, let assignment = assignment(for: agentID, name: name) else { return nil }
        if assignment.kind == .lead, let leadSet {
            return atlas(theme: leadSet, character: assignment.index, appearance: appearance)
        }
        return atlas(theme: theme, character: assignment.index, appearance: appearance)
    }

    func atlas(theme: AgentCharacterTheme, character: Int, appearance: AgentCharacterAtlas.Appearance) -> AgentCharacterSpriteAtlas? {
        let key = AtlasKey(themeID: theme.id, character: character, appearance: appearance)
        if let built = atlases[key] { return built }
        // A roster's art is decoded off the main thread: ask for it and draw
        // nothing until it arrives (a change notification re-applies sprites).
        if theme.isLazy {
            requestLoad(theme: theme, character: character, appearance: appearance)
            return nil
        }
        guard let built = AgentCharacterSpriteAtlas(theme: theme, character: character, appearance: appearance) else { return nil }
        atlasBuilds += 1
        // Only the selected set's atlases are kept; a preview of another set is not.
        if theme.id == self.theme?.id || theme.id == leadSet?.id { atlases[key] = built }
        return built
    }

    // MARK: Lazy sets (image rosters)

    private var pendingLoads: Set<AtlasKey> = []
    /// Atlases kept for the selected set before the oldest are dropped.
    static let maximumResidentAtlases = 256

    private func requestLoad(theme: AgentCharacterTheme, character: Int, appearance: AgentCharacterAtlas.Appearance) {
        let key = AtlasKey(themeID: theme.id, character: character, appearance: appearance)
        guard pendingLoads.insert(key).inserted else { return }
        Task { @MainActor in
            let built = await self.loadAtlas(theme: theme, character: character, appearance: appearance)
            self.pendingLoads.remove(key)
            if built != nil, self.isEnabled { NotificationCenter.default.post(name: Self.didChangeNotification, object: self) }
        }
    }

    /// `theme`'s character `character` as an atlas, its art decoded and its pixels
    /// laid out off the main thread; only the image wrapper is made here. Kept
    /// (bounded) when `theme` is the shown set.
    func loadAtlas(theme: AgentCharacterTheme, character: Int, appearance: AgentCharacterAtlas.Appearance) async -> AgentCharacterSpriteAtlas? {
        let key = AtlasKey(themeID: theme.id, character: character, appearance: appearance)
        if let built = atlases[key] { return built }
        let loaded = await Task.detached(priority: .userInitiated) { () -> (AgentCharacterAtlas, AgentCharacter)? in
            guard let art = theme.character(at: character) else { return nil }
            return (AgentCharacterAtlas(theme: theme, art: art, appearance: appearance), art)
        }.value
        guard let loaded, let built = AgentCharacterSpriteAtlas(atlas: loaded.0, art: loaded.1) else { return nil }
        atlasBuilds += 1
        if theme.id == self.theme?.id || theme.id == leadSet?.id {
            if atlases.count >= Self.maximumResidentAtlases { atlases.removeAll() }
            atlases[key] = built
        }
        return built
    }

    // MARK: Shared agents' sets (agent-chrome)

    private struct SharedAtlasKey: Hashable {
        let set: String
        let assignment: AgentCharacterAssignment
        let appearance: AgentCharacterAtlas.Appearance
    }
    /// Atlases of sets other Macs' shared agents draw, keyed by the set's key
    /// (with its content hash), never by id: a guest's own set can share an id.
    private var sharedAtlases: [SharedAtlasKey: AgentCharacterSpriteAtlas] = [:]
    private var sharedLeadSets: [String: AgentCharacterTheme] = [:]
    static let maximumSharedAtlases = 48

    func sharedAtlas(set: SharedAgentCharacterSet, assignment: AgentCharacterAssignment,
                     appearance: AgentCharacterAtlas.Appearance) -> AgentCharacterSpriteAtlas? {
        let key = SharedAtlasKey(set: set.key, assignment: assignment, appearance: appearance)
        if let built = sharedAtlases[key] { return built }
        let theme: AgentCharacterTheme
        if assignment.kind == .lead {
            if sharedLeadSets[set.key] == nil { sharedLeadSets[set.key] = set.theme.leadSet }
            guard let lead = sharedLeadSets[set.key] else { return nil }
            theme = lead
        } else {
            theme = set.theme
        }
        guard assignment.index >= 0, assignment.index < theme.characterCount,
              let built = AgentCharacterSpriteAtlas(theme: theme, character: assignment.index, appearance: appearance)
        else { return nil }
        atlasBuilds += 1
        if sharedAtlases.count >= Self.maximumSharedAtlases { sharedAtlases.removeAll(); sharedLeadSets.removeAll() }
        sharedAtlases[key] = built
        return built
    }

    /// The plan for one agent now, honouring motion settings.
    func plan(for snapshot: AgentCharacterSnapshot, now: Date) -> AgentCharacterPlan {
        var snapshot = snapshot
        snapshot.allowsMotion = snapshot.allowsMotion && allowsMotion
        return AgentCharacterPose.resolve(snapshot, now: now)
    }

    // MARK: Time alone (slowing at 40 s, dozing at 180 s)

    /// One shared one-shot timer for every surface whose plan changes by time
    /// alone, set for the earliest deadline. Not a timer per sprite and nothing per
    /// frame: it fires at most twice per quiet spell per agent.
    private final class Revisit {
        weak var owner: AgentCharacterRevisiting?
        var at: Date
        init(owner: AgentCharacterRevisiting, at: Date) { self.owner = owner; self.at = at }
    }
    private var revisits: [ObjectIdentifier: Revisit] = [:]
    private var revisitTimer: Timer?
    private var revisitFireAt: Date?
    var pendingRevisitsForQA: Int { revisits.count }

    func scheduleRevisit(for owner: AgentCharacterRevisiting, at date: Date?) {
        let key = ObjectIdentifier(owner)
        guard let date else { revisits[key] = nil; return }
        if let existing = revisits[key] { existing.at = date } else { revisits[key] = Revisit(owner: owner, at: date) }
        if revisitFireAt.map({ date < $0 }) ?? true { armRevisitTimer(at: date) }
    }

    private func armRevisitTimer(at date: Date) {
        revisitTimer?.invalidate()
        revisitFireAt = date
        let timer = Timer(fire: date, interval: 0, repeats: false) { _ in
            MainActor.assumeIsolated { AgentCharacterController.shared.fireRevisits() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        revisitTimer = timer
    }

    func fireRevisits(now: Date = Date()) {
        revisitTimer = nil
        revisitFireAt = nil
        var due: [AgentCharacterRevisiting] = []
        for (key, entry) in revisits {
            guard let owner = entry.owner else { revisits[key] = nil; continue }
            if entry.at <= now.addingTimeInterval(0.5) {
                revisits[key] = nil
                due.append(owner)
            }
        }
        // Each owner re-resolves and schedules its next deadline, if any.
        for owner in due { owner.revisitCharacter(now: now) }
        if let next = revisits.values.map(\.at).min() { armRevisitTimer(at: next) }
    }

    /// A character's drawn size in points: its art at a whole number of device
    /// pixels per art pixel for `backingScale` (`Size.devicePixelsPerArtPixel`).
    func spriteSize(of atlas: AgentCharacterSpriteAtlas, backingScale: CGFloat,
                    size: AgentCharacterConfig.Size? = nil) -> NSSize {
        let perArtPixel = CGFloat((size ?? self.size).pointsPerArtPixel(backingScale: Double(backingScale)))
        let themeScale = CGFloat(theme?.scale ?? 1)
        return NSSize(width: CGFloat(atlas.atlas.frameWidth) / themeScale * perArtPixel,
                      height: CGFloat(atlas.atlas.frameHeight) / themeScale * perArtPixel)
    }

    static func appearance(of view: NSView) -> AgentCharacterAtlas.Appearance {
        view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }
}
