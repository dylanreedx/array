import Foundation

// The file channel that makes `spawn_agent` collectable.
//
// Witnessed live 2026-08-22: a managed pi agent's model called Array's
// `spawn_agent` tool twice; both children ran, but the tool is fire-and-forget,
// so the model had no way to collect their results, slept in a loop, gave up
// and redid the work itself. Separately, when Array REFUSED a spawn the model
// still saw "spawned: <role>" — `refuseSpawn` synthesizes transcript items the
// model never receives.
//
// The channel is deliberately a FILE, not IPC: production pi is one process
// per turn (`PiAgentRunner`), the extension is re-instantiated every turn and
// keeps no memory across turns, and pi enforces no tool timeout — so
// collection simply polls
// `<parent cwd>/.array/spawn-results/<toolCallId>.json` until every requested
// handle reaches a terminal status. Collection is now the collect channel's
// alone (`array-workspace-mcp`'s `wait_agents`, for an agent Array does not
// run); an agent Array runs, pi included, has every result delivered. `.array/` is project-local scratch, keyed
// by the parent's working directory — the same directory `ctx.cwd` names
// inside the extension.
//
// Array writes three times per spawn:
//   1. `refused`   — synchronously, with the refusal reason (the first time a
//                    refusal is visible to the MODEL rather than only the UI),
//   2. `spawned`   — right after a successful launch,
//   3. terminal    — from the child's `.turnCompleted`, carrying the child's
//                    final assistant text (capped; truncation is noted).
public struct SpawnResultFile: Codable, Equatable, Sendable {
    public static let currentSchema = 1
    private static let pruneEnumerations = QACounter()
    private static let pruneDecodes = QACounter()
    public static var pruneEnumerationsForQA: Int { pruneEnumerations.value }
    public static var pruneDecodesForQA: Int { pruneDecodes.value }
    /// Bytes of `finalText` kept in a terminal result. The child's full answer
    /// stays in its own transcript; this is a courier, not an archive.
    public static let finalTextByteCap = 32 * 1024

    public enum Status: String, Codable, Sendable {
        case deliveryPending = "delivery_pending"
        case alreadyDelivered = "already_delivered"
        case spawned
        case refused
        case completed
        case failed
        case interrupted
    }

    public var turnIdentity: String?
    public var recipientId: UUID?
    public var deliveredVia: String?
    public var deliveryReceipt: String?

    public var schema: Int
    public var toolCallId: String
    public var status: Status
    public var agentId: UUID?
    public var role: String?
    public var reason: String?
    public var finalText: String?
    /// True when `finalText` was cut at `finalTextByteCap`.
    public var finalTextTruncated: Bool?
    public var endedAt: Date?
    /// `.plans/102` P2a: the `array_report` the child filed during the turn
    /// this result settles. Absent (and not encoded) when it filed none, so a
    /// courier without a report is the same file as before.
    public var report: AgentReport?

    public init(
        schema: Int = SpawnResultFile.currentSchema,
        toolCallId: String,
        status: Status,
        agentId: UUID? = nil,
        role: String? = nil,
        reason: String? = nil,
        finalText: String? = nil,
        finalTextTruncated: Bool? = nil,
        endedAt: Date? = nil,
        report: AgentReport? = nil,
        turnIdentity: String? = nil,
        recipientId: UUID? = nil,
        deliveredVia: String? = nil,
        deliveryReceipt: String? = nil
    ) {
        self.turnIdentity = turnIdentity
        self.recipientId = recipientId
        self.deliveredVia = deliveredVia
        self.deliveryReceipt = deliveryReceipt
        self.schema = schema
        self.toolCallId = toolCallId
        self.status = status
        self.agentId = agentId
        self.role = role
        self.reason = reason
        self.finalText = finalText
        self.finalTextTruncated = finalTextTruncated
        self.endedAt = endedAt
        self.report = report
    }

    /// `<parent cwd>/.array/spawn-results` — the directory the extension polls.
    public static func directory(parentCwd: String) -> URL {
        URL(fileURLWithPath: parentCwd, isDirectory: true)
            .appendingPathComponent(".array", isDirectory: true)
            .appendingPathComponent("spawn-results", isDirectory: true)
    }

    /// The handle becomes a path component, so it is validated as one — the
    /// same rule `ObservedRunHandle.validated` applies to pi's runId. nil means
    /// "do not write a file for this call".
    public static func validatedHandle(_ toolCallId: String?) -> String? {
        guard let trimmed = toolCallId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed.count <= 256,
              !trimmed.hasPrefix("."), !trimmed.contains("/"), !trimmed.contains("\\"),
              trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        return trimmed
    }

    public static func url(parentCwd: String, handle: String) -> URL {
        directory(parentCwd: parentCwd).appendingPathComponent("\(handle).json", isDirectory: false)
    }

    /// Cap model-bound text at `finalTextByteCap` UTF-8 bytes on a character
    /// boundary. Returns the kept text and whether anything was cut.
    public static func cappedFinalText(_ text: String) -> (text: String, truncated: Bool) {
        guard text.utf8.count > finalTextByteCap else { return (text, false) }
        var kept = ""
        var bytes = 0
        for character in text {
            let size = String(character).utf8.count
            if bytes + size > finalTextByteCap { break }
            kept.append(character)
            bytes += size
        }
        return (kept, true)
    }

    /// The courier as last written, or nil when there is none (or it is
    /// unreadable). `operation.get` reads it for a delegated child's answer.
    public static func read(parentCwd: String, handle: String) -> SpawnResultFile? {
        guard let handle = validatedHandle(handle),
              let data = try? Data(contentsOf: url(parentCwd: parentCwd, handle: handle)) else { return nil }
        return try? JSONCodec.makeDecoder().decode(SpawnResultFile.self, from: data)
    }

    public struct Delivery: Codable, Equatable, Sendable {
        public enum Phase: String, Codable, Sendable { case available, offered, stagingWake, delivered }
        public var phase: Phase = .available
        public var helper: UUID
        public var turn: String
        public var recipient: UUID
        public var receipt = UUID().uuidString
        public var requestId: String?
        public var leaseUntil: Date?
        public var wakeID: UUID?
        public var text: String?
        public var capturedReport: Bool?
        public var result: SpawnResultFile?
        public var dueAt: Date
        public var completedAt: Date
        public var via: String?
        /// A helper turn held as progress (background work still running, no
        /// report). The process that holds it delivers it on release; a
        /// relaunch, which no longer holds it, replays it once.
        public var held: Bool?
        public init(helper: UUID, turn: String, recipient: UUID, wakeID: UUID? = nil, text: String? = nil, now: Date) {
            self.helper = helper; self.turn = turn; self.recipient = recipient
            self.wakeID = wakeID; self.text = text; self.dueAt = now.addingTimeInterval(8); self.completedAt = now
        }
    }
    public static func deliveryURL(parentCwd: String, helper: UUID, turn: String, recipient: UUID) -> URL? {
        guard validatedHandle(turn) != nil else { return nil }
        return directory(parentCwd: parentCwd).appendingPathComponent(".deliveries", isDirectory: true)
            .appendingPathComponent("\(helper.uuidString)-\(turn)-\(recipient.uuidString).json")
    }
    public static func delivery(parentCwd: String, helper: UUID, turn: String, recipient: UUID) throws -> Delivery? {
        guard let url = deliveryURL(parentCwd: parentCwd, helper: helper, turn: turn, recipient: recipient) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        do { return try JSONCodec.makeDecoder().decode(Delivery.self, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
    public static func saveDelivery(_ delivery: Delivery, parentCwd: String) throws {
        guard let url = deliveryURL(parentCwd: parentCwd, helper: delivery.helper, turn: delivery.turn, recipient: delivery.recipient) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try AtomicWriter(retainedBackups: 0).write(delivery, to: url)
    }
    /// A lead's subscription to a helper it reached only by `agent.message`:
    /// durable beside the delivery records, so a relaunch still knows where
    /// that helper's result goes. Removed when the message settles.
    public struct MessageSubscription: Codable, Equatable, Sendable {
        public var helper: UUID
        public var recipient: UUID
        public var handle: String
        public var baseline: Date
        public init(helper: UUID, recipient: UUID, handle: String, baseline: Date) {
            self.helper = helper; self.recipient = recipient; self.handle = handle; self.baseline = baseline
        }
    }
    private static func subscriptionsDirectory(parentCwd: String) -> URL {
        directory(parentCwd: parentCwd).appendingPathComponent(".deliveries", isDirectory: true)
            .appendingPathComponent("subscriptions", isDirectory: true)
    }
    private static func subscriptionURL(parentCwd: String, helper: UUID, recipient: UUID, handle: String) -> URL? {
        guard validatedHandle(handle) != nil else { return nil }
        return subscriptionsDirectory(parentCwd: parentCwd)
            .appendingPathComponent("\(helper.uuidString)-\(recipient.uuidString)-\(handle).json")
    }
    public static func saveSubscription(_ subscription: MessageSubscription, parentCwd: String) throws {
        guard let url = subscriptionURL(parentCwd: parentCwd, helper: subscription.helper,
                                        recipient: subscription.recipient, handle: subscription.handle) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try AtomicWriter(retainedBackups: 0).write(subscription, to: url)
    }
    public static func removeSubscription(parentCwd: String, helper: UUID, recipient: UUID, handle: String) {
        guard let url = subscriptionURL(parentCwd: parentCwd, helper: helper, recipient: recipient, handle: handle) else { return }
        try? FileManager.default.removeItem(at: url)
    }
    /// This lead's own subscriptions only (the file name carries its id).
    public static func subscriptions(parentCwd: String, recipient: UUID) -> [MessageSubscription] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: subscriptionsDirectory(parentCwd: parentCwd),
                                                                 includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.lastPathComponent.contains("-\(recipient.uuidString)-") }.compactMap {
            try? JSONCodec.makeDecoder().decode(MessageSubscription.self, from: Data(contentsOf: $0))
        }.filter { $0.recipient == recipient }
    }

    /// `CONTINUUM_LEGACY_SUBSCRIPTION_SCAN=1` restores one directory listing and
    /// one substring search per lead. The RED arm of `--subscription-scan-check`.
    nonisolated(unsafe) public static var legacySubscriptionScan =
        ProcessInfo.processInfo.environment["CONTINUUM_LEGACY_SUBSCRIPTION_SCAN"] != nil
    private static let subscriptionListings = QACounter()
    public static var subscriptionListingsForQA: Int { subscriptionListings.value }

    /// Every lead's subscriptions for a restore, keyed by lead. Leads in one
    /// project share a directory, and restore asked each of them to list and
    /// search it (1.7 s of a boot with 147 agents): list each directory once and
    /// read the recipient straight out of the file name
    /// (`<helper>-<recipient>-<handle>.json`, UUIDs are 36 characters).
    public static func subscriptions(leads: [(cwd: String, id: UUID)]) -> [UUID: [MessageSubscription]] {
        var result: [UUID: [MessageSubscription]] = [:]
        if legacySubscriptionScan {
            for lead in leads {
                subscriptionListings.increment()
                let rows = subscriptions(parentCwd: lead.cwd, recipient: lead.id)
                if !rows.isEmpty { result[lead.id] = rows }
            }
            return result
        }
        let byCwd = Dictionary(grouping: leads, by: \.cwd)
        for (cwd, group) in byCwd {
            subscriptionListings.increment()
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: subscriptionsDirectory(parentCwd: cwd), includingPropertiesForKeys: nil)) ?? []
            guard !urls.isEmpty else { continue }
            let wanted = Dictionary(uniqueKeysWithValues: group.map { ($0.id.uuidString, $0.id) })
            for url in urls {
                let name = url.lastPathComponent
                guard name.count > 74 else { continue }
                let start = name.index(name.startIndex, offsetBy: 37)
                let end = name.index(start, offsetBy: 36)
                guard name[name.index(before: start)] == "-", name[end] == "-",
                      let lead = wanted[String(name[start..<end])],
                      let row = try? JSONCodec.makeDecoder().decode(MessageSubscription.self, from: Data(contentsOf: url)),
                      row.recipient == lead else { continue }
                result[lead, default: []].append(row)
            }
        }
        return result
    }

    /// Drops DELIVERED rows only (a pending row is a result nobody has had):
    /// those for `helper` or `recipient` when given, and any older than
    /// `before`. File names carry both ids, so unmatched rows are not decoded.
    public static func pruneDeliveredRows(parentCwd: String, helper: UUID? = nil, recipient: UUID? = nil,
                                          before: Date? = nil) {
        let dir = directory(parentCwd: parentCwd).appendingPathComponent(".deliveries")
        pruneEnumerations.increment()
        guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in urls where url.pathExtension == "json" {
            let name = url.lastPathComponent
            let named = (helper.map { name.hasPrefix($0.uuidString + "-") } ?? false)
                || (recipient.map { name.hasSuffix("-\($0.uuidString).json") } ?? false)
            guard named || before != nil else { continue }
            pruneDecodes.increment()
            guard let row = try? JSONCodec.makeDecoder().decode(Delivery.self, from: Data(contentsOf: url)),
                  row.phase == .delivered, named || (before.map { row.completedAt < $0 } ?? false) else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }
    public static func removeDelivery(parentCwd: String, helper: UUID, turn: String, recipient: UUID) {
        guard let url = deliveryURL(parentCwd: parentCwd, helper: helper, turn: turn, recipient: recipient) else { return }
        try? FileManager.default.removeItem(at: url)
    }
    public static func deliveries(parentCwd: String, recipient: UUID) throws -> [Delivery] {
        let urls = try journalFiles(parentCwd: parentCwd)
        // The file name ends in the recipient (deliveryURL). Every lead in the
        // project shares this directory; decode only this lead's own records.
        let suffix = "-\(recipient.uuidString).json"
        return try urls.filter { $0.lastPathComponent.hasSuffix(suffix) }.map {
            try JSONCodec.makeDecoder().decode(Delivery.self, from: Data(contentsOf: $0))
        }.filter { $0.recipient == recipient }
    }
    /// `CONTINUUM_LEGACY_DELIVERY_SCAN=1` restores one directory listing per
    /// lead. The RED arm of `--boot-read-budget-check`.
    nonisolated(unsafe) public static var legacyDeliveryScan =
        ProcessInfo.processInfo.environment["CONTINUUM_LEGACY_DELIVERY_SCAN"] != nil
    private static let deliveryListings = QACounter()
    public static var deliveryListingsForQA: Int { deliveryListings.value }

    /// Many leads' deliveries at once, each lead's answer its own: leads of one
    /// checkout share a journal, and asking each of them to list and search it
    /// held the main thread for most of a minute after a launch (365 leads,
    /// 1,100 rows). One listing per journal; the recipient is read out of the
    /// file name (`<helper>-<hash>-<recipient>.json`).
    public static func deliveries(leads: [(cwd: String, id: UUID)]) -> [UUID: Result<[Delivery], Error>] {
        var result: [UUID: Result<[Delivery], Error>] = [:]
        if legacyDeliveryScan {
            for lead in leads {
                result[lead.id] = Result { try deliveries(parentCwd: lead.cwd, recipient: lead.id) }
            }
            return result
        }
        for (cwd, group) in Dictionary(grouping: leads, by: \.cwd) {
            let urls: [URL]
            do { urls = try journalFiles(parentCwd: cwd) }
            catch {
                for lead in group { result[lead.id] = .failure(error) }
                continue
            }
            let wanted = Dictionary(group.map { ($0.id.uuidString, $0.id) }, uniquingKeysWith: { first, _ in first })
            for lead in group { result[lead.id] = .success([]) }
            for url in urls {
                let name = url.lastPathComponent
                guard name.hasSuffix(".json"), name.count > 42,
                      let lead = wanted[String(name.dropLast(5).suffix(36))],
                      case var .success(rows) = result[lead] else { continue }
                do {
                    let row = try JSONCodec.makeDecoder().decode(Delivery.self, from: Data(contentsOf: url))
                    if row.recipient == lead { rows.append(row); result[lead] = .success(rows) }
                } catch { result[lead] = .failure(error) }
            }
        }
        return result
    }
    private static func journalFiles(parentCwd: String) throws -> [URL] {
        deliveryListings.increment()
        let dir = directory(parentCwd: parentCwd).appendingPathComponent(".deliveries")
        do { return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }
    public static func markDelivered(_ delivery: Delivery, parentCwd: String,
                                     onCourierRead: ((String) -> Void)? = nil) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory(parentCwd: parentCwd), includingPropertiesForKeys: nil)) ?? []
        for url in files where url.pathExtension == "json" {
            let handle = url.deletingPathExtension().lastPathComponent
            onCourierRead?(handle)
            guard var file = read(parentCwd: parentCwd, handle: handle),
                  file.agentId == delivery.helper, file.turnIdentity == delivery.turn, file.recipientId == delivery.recipient else { continue }
            file.deliveredVia = delivery.via; file.deliveryReceipt = delivery.receipt
            write(file, parentCwd: parentCwd)
        }
    }
    /// Identity of one durable recipient/turn, shared by every matching courier.
    fileprivate struct DeliveryMarkKey: Hashable {
        let helper: UUID
        let turn: String
        let recipient: UUID
        init(_ delivery: Delivery) {
            helper = delivery.helper; turn = delivery.turn; recipient = delivery.recipient
        }
        init?(_ file: SpawnResultFile) {
            guard let helper = file.agentId, let turn = file.turnIdentity,
                  let recipient = file.recipientId else { return nil }
            self.helper = helper; self.turn = turn; self.recipient = recipient
        }
    }

    /// Marks one committed occurrence from a snapshot of matching handles.
    /// The supervisor prepares this after staging and uses it synchronously,
    /// without an await, while the main actor owns all courier mutations.
    fileprivate struct PreparedDeliveryMarks {
        fileprivate let parentCwd: String
        fileprivate let handles: [DeliveryMarkKey: [String]]?
        fileprivate let onCourierRead: ((String) -> Void)?

        fileprivate func mark(_ delivery: Delivery) {
            guard let handles else {
                // Preserve the old best-effort scan if enumeration failed.
                SpawnResultFile.markDelivered(delivery, parentCwd: parentCwd, onCourierRead: onCourierRead)
                return
            }
            let key = DeliveryMarkKey(delivery)
            for handle in handles[key] ?? [] {
                // Read again so a replaced courier cannot be overwritten or
                // marked for a different helper, turn, or recipient.
                onCourierRead?(handle)
                guard var file = SpawnResultFile.read(parentCwd: parentCwd, handle: handle),
                      DeliveryMarkKey(file) == key else { continue }
                file.deliveredVia = delivery.via
                file.deliveryReceipt = delivery.receipt
                SpawnResultFile.write(file, parentCwd: parentCwd)
            }
        }
    }

    /// Read each courier at most once to find all matches for one admitted
    /// group, then re-read a match at commit. Legacy courier files work without
    /// an index or migration. The caller must not suspend between preparation
    /// and marking, otherwise a new courier could arrive after enumeration.
    fileprivate static func prepareDeliveryMarks(_ deliveries: [Delivery], parentCwd: String,
                                            onCourierRead: ((String) -> Void)? = nil) -> PreparedDeliveryMarks {
        let keys = Set(deliveries.map(DeliveryMarkKey.init))
        guard !keys.isEmpty else {
            return PreparedDeliveryMarks(parentCwd: parentCwd, handles: [:], onCourierRead: onCourierRead)
        }
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory(parentCwd: parentCwd), includingPropertiesForKeys: nil) else {
            return PreparedDeliveryMarks(parentCwd: parentCwd, handles: nil, onCourierRead: onCourierRead)
        }
        var handles: [DeliveryMarkKey: [String]] = [:]
        for url in files where url.pathExtension == "json" {
            let handle = url.deletingPathExtension().lastPathComponent
            onCourierRead?(handle)
            guard let file = read(parentCwd: parentCwd, handle: handle) else {
                // A transient read/decode failure may clear before a delivery
                // commits. Keep the old per-delivery scan in that case so a
                // newly readable courier is not silently omitted.
                return PreparedDeliveryMarks(parentCwd: parentCwd, handles: nil, onCourierRead: onCourierRead)
            }
            guard let key = DeliveryMarkKey(file), keys.contains(key) else { continue }
            handles[key, default: []].append(handle)
        }
        return PreparedDeliveryMarks(parentCwd: parentCwd, handles: handles, onCourierRead: onCourierRead)
    }
    /// Commit each occurrence and mark its couriers before the next commit.
    /// Preparation and marking cannot span an async suspension; the workspace
    /// host's single main-actor owner serializes its courier writes.
    public static func commitAndMarkDeliveries(_ deliveries: [Delivery], parentCwd: String,
                                               onCourierRead: ((String) -> Void)? = nil,
                                               qaOnPrepared: (() -> Void)? = nil,
                                               qaBeforeCommit: ((Delivery) throws -> Void)? = nil) throws {
        let prepared = prepareDeliveryMarks(deliveries, parentCwd: parentCwd, onCourierRead: onCourierRead)
        qaOnPrepared?()
        for delivery in deliveries {
            try qaBeforeCommit?(delivery)
            try saveDelivery(delivery, parentCwd: parentCwd)
            prepared.mark(delivery)
        }
    }
    public func compactDeliveryResult(_ delivery: Delivery, pending: Bool = false, pushed: Bool = false) -> SpawnResultFile {
        var result = self
        result.status = pending ? .deliveryPending : .alreadyDelivered
        result.finalText = nil; result.finalTextTruncated = nil; result.report = nil
        result.deliveryReceipt = pushed && pending ? nil : delivery.receipt
        result.reason = pushed && pending
            ? "Array delivers this result to you as a message: end your turn or keep working, and it arrives by itself. Do not collect it."
            : pending
            ? "Helper delivery pending; retry after its bounded collection lease."
            : "Helper turn already delivered; see the earlier helper update or collected result. To recover a lost response, repeat operation.get with deliveryReceipt \(delivery.receipt)."
        return result
    }
    /// Host-only: caller identity comes from the authenticated HTTP/stdio bridge,
    /// never from a courier or extension environment variable. Actor-serialized.
    /// `pushed`: the recipient is on the push channel (`WorkspaceResultDelivery`).
    /// Its results reach it only by delivery, so a lookup before that delivery
    /// reports the status and offers no body or lease; afterwards it gets the
    /// compact pointer, and a matching receipt still recovers a lost response.
    public static func collect(parentCwd: String, handle: String, recipient: UUID, requestId: String,
                               receipt: String? = nil, acknowledge: Bool = false, now: Date = Date(),
                               snapshot: SpawnResultFile? = nil, pushed: Bool = false) throws -> SpawnResultFile? {
        let saved = try deliveries(parentCwd: parentCwd, recipient: recipient).first {
            $0.result?.toolCallId == handle && ((receipt != nil && $0.receipt == receipt) || $0.requestId == requestId)
        }
        let file: SpawnResultFile
        if let savedSnapshot = saved?.result { file = savedSnapshot }
        else if let snapshot { file = snapshot }
        else {
            guard let handle = validatedHandle(handle) else { throw CocoaError(.fileReadInvalidFileName) }
            do { file = try JSONCodec.makeDecoder().decode(SpawnResultFile.self, from: Data(contentsOf: url(parentCwd: parentCwd, handle: handle))) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        }
        guard file.recipientId == recipient else { throw CocoaError(.fileReadNoPermission) }
        guard file.status != .spawned, let helper = file.agentId, let turn = file.turnIdentity else { return file }
        var state = try saved ?? delivery(parentCwd: parentCwd, helper: helper, turn: turn, recipient: recipient)
            ?? Delivery(helper: helper, turn: turn, recipient: recipient, now: now)
        if pushed {
            guard state.phase == .delivered else { return file.compactDeliveryResult(state, pending: true, pushed: true) }
            if let receipt, receipt == state.receipt { var replay = file; replay.deliveryReceipt = state.receipt; return replay }
            return file.compactDeliveryResult(state)
        }
        if acknowledge {
            guard receipt == state.receipt, state.phase == .offered || state.phase == .delivered else {
                throw CocoaError(.fileReadCorruptFile)
            }
            state.phase = .delivered; state.via = state.via ?? "collection"; state.leaseUntil = nil
            try saveDelivery(state, parentCwd: parentCwd)
            markDelivered(state, parentCwd: parentCwd)
            return file.compactDeliveryResult(state)
        }
        if state.phase == .stagingWake { return file.compactDeliveryResult(state, pending: true) }
        if state.phase == .delivered {
            if receipt == state.receipt || state.requestId == requestId {
                var replay = file; replay.deliveryReceipt = state.receipt; return replay
            }
            return file.compactDeliveryResult(state)
        }
        if state.phase == .offered, (state.leaseUntil ?? .distantPast) > now {
            if state.requestId == requestId || receipt == state.receipt {
                var replay = file; replay.deliveryReceipt = state.receipt; return replay
            }
            return file.compactDeliveryResult(state, pending: true)
        }
        state.phase = .offered; state.requestId = requestId; state.receipt = UUID().uuidString
        state.result = file
        state.leaseUntil = now.addingTimeInterval(30)
        try saveDelivery(state, parentCwd: parentCwd)
        var offered = file; offered.deliveryReceipt = state.receipt
        return offered
    }

    /// Atomic write via the records' own idiom (no backups: one file per call,
    /// last status wins). Failures are reported, not thrown — a result file is
    /// best-effort courier state and must never fail a spawn.
    @discardableResult
    public static func write(
        _ result: SpawnResultFile,
        parentCwd: String,
        warn: (String) -> Void = { _ in }
    ) -> Bool {
        guard let handle = validatedHandle(result.toolCallId) else { return false }
        var result = result
        if let helper = result.agentId, let turn = result.turnIdentity, let recipient = result.recipientId {
            do {
                if var state = try delivery(parentCwd: parentCwd, helper: helper, turn: turn, recipient: recipient) {
                    if state.phase == .available { state.result = result; try saveDelivery(state, parentCwd: parentCwd) }
                    if state.phase == .delivered { result.deliveredVia = state.via; result.deliveryReceipt = state.receipt }
                }
            } catch { warn("Helper courier journal unavailable; result remains retryable") }
        }
        do {
            try AtomicWriter(retainedBackups: 0).write(result, to: url(parentCwd: parentCwd, handle: handle))
            return true
        } catch {
            warn("SpawnResultFile: could not write \(result.status.rawValue) for \(handle): \(error)")
            return false
        }
    }
}
