import AppKit
import ContinuumRevivedCore
import Foundation

@MainActor
protocol FocusSurfaceAdapter: AnyObject {
    var focusSurfaceID: FocusSurfaceID { get }
    var focusSurfaceKind: FocusSurfaceKind { get }
    func acquireFocus(reason: FocusRequest) -> Bool
    func releaseFocus(reason: FocusRequest)
    func canHandleReservedShortcut(_ shortcut: ReservedShortcut) -> Bool
}

@MainActor
final class FocusBroker {
    private var adapters: [FocusSurfaceID: FocusSurfaceAdapter] = [:]
    private var modalSnapshots: [FocusModalKind: FocusSurfaceID?] = [:]
    private var tileSpawnedDuringModal = false

    var navKeymap: NavKeymap = .default
    private(set) var activeSurface: FocusSurfaceID? {
        didSet { noteSurfaceChange(from: oldValue, to: activeSurface) }
    }
    /// When each tile last had keyboard focus: stamped as it takes focus AND as
    /// it lets go, so a tile read for ten minutes and then left (to another tile,
    /// the canvas, a modal such as Focus Mode) was in use a moment ago. Every
    /// assignment of `activeSurface` passes through here, so no path misses it.
    private(set) var tileFocusedAt: [UUID: Date] = [:]
    var focusClock: () -> Date = { Date() }
    private func noteSurfaceChange(from previous: FocusSurfaceID?, to next: FocusSurfaceID?) {
        guard previous != next else { return }
        let now = focusClock()
        if case let .tile(id)? = previous { tileFocusedAt[id] = now }
        if case let .tile(id)? = next { tileFocusedAt[id] = now }
    }
    var onAcceptedTileFocus: ((UUID) -> Void)?
    /// Reason-aware mirror for app-level history. The canvas lockstep hook stays
    /// reason-agnostic; history must be able to ignore modal restores/recovery.
    var onAcceptedTileFocusWithReason: ((UUID, FocusRequest) -> Void)?

    /// The APP's accepted-focus hook, owned separately from the controller's.
    /// M1.10 (`.plans/46`).
    ///
    /// `ZoneRuntimeController.attachUI` used to capture whatever
    /// `onAcceptedTileFocusWithReason` held and chain onto it. Two things went
    /// wrong. At boot, `installAcceptedTileFocusHook()` runs right AFTER `attachUI`
    /// and overwrote the composite, so `recoverManagedSessionOnFocus` has been dead
    /// on the launch path. And once workspace switching actually reaches
    /// `attachActiveControllerUI`, every switch would chain another link onto the
    /// live closure, so the chain — and the number of times the app hook fires per
    /// focus — would grow without bound.
    ///
    /// Two fields, one owner each, and the broker invokes both: the app sets this
    /// one, the attached controller owns `onAcceptedTileFocusWithReason`. Neither
    /// can overwrite the other, and re-attaching a controller cannot drop the app's
    /// hook or double-fire it.
    var appAcceptedTileFocusWithReason: ((UUID, FocusRequest) -> Void)?
    /// Fires whenever scope settles on the canvas (i.e. leaves all tiles).
    /// Mirrors `onAcceptedTileFocus`; lets the canvas clear the focus border
    /// when the scope is no longer a tile (`onAcceptedTileFocus` covers the
    /// tile→tile transition, this covers tile→canvas).
    var onAcceptedCanvasScope: (() -> Void)?
    var activationFallbackSurfaces: (() -> [FocusSurfaceID])?

    func register(_ adapter: FocusSurfaceAdapter) {
        adapters[adapter.focusSurfaceID] = adapter
    }

    /// QA: the adapter registered for `id`, so a leg can prove a replaced view
    /// left the broker and its successor took the slot.
    func qaAdapter(for id: FocusSurfaceID) -> FocusSurfaceAdapter? { adapters[id] }

    func unregister(_ id: FocusSurfaceID) {
        if activeSurface == id {
            adapters[id]?.releaseFocus(reason: .recovery)
            activeSurface = nil
        }
        adapters.removeValue(forKey: id)
    }

    func acceptExistingFocus(_ id: FocusSurfaceID, reason: FocusRequest) {
        guard case .modal = id else {
            guard adapters[id] != nil else { return }
            if let previous = activeSurface, previous != id {
                adapters[previous]?.releaseFocus(reason: reason)
            }
            activeSurface = id
            if case let .tile(tileId) = id {
                notifyAcceptedTileFocus(tileId, reason: reason)
            } else {
                onAcceptedCanvasScope?()
            }
            return
        }
        activeSurface = id
        onAcceptedCanvasScope?()
    }

    @discardableResult
    func requestFocus(_ id: FocusSurfaceID, reason: FocusRequest) -> Bool {
        if reason == .tileSpawned, !modalSnapshots.isEmpty {
            tileSpawnedDuringModal = true
        }

        if case .modal = id {
            activeSurface = id
            onAcceptedCanvasScope?()
            return true
        }

        guard let adapter = adapters[id], adapter.acquireFocus(reason: reason) else {
            return false
        }

        if let previous = activeSurface, previous != id {
            adapters[previous]?.releaseFocus(reason: reason)
        }
        activeSurface = id
        if case let .tile(tileId) = id {
            notifyAcceptedTileFocus(tileId, reason: reason)
        } else {
            onAcceptedCanvasScope?()
        }
        return true
    }

    private func notifyAcceptedTileFocus(_ tileId: UUID, reason: FocusRequest) {
        onAcceptedTileFocus?(tileId)
        // M1.10: two owners, both invoked. The controller's hook and the app's used
        // to share one field, so whichever was assigned last silently replaced the
        // other — at boot that was the app, which is why the controller's
        // managed-session recovery never ran.
        onAcceptedTileFocusWithReason?(tileId, reason)
        appAcceptedTileFocusWithReason?(tileId, reason)
    }

    /// The single funnel for entering a non-modal focus scope. Routes through
    /// the existing `requestFocus`/`acceptExistingFocus` so `activeSurface` is
    /// set exactly as before, and (via `onAcceptedTileFocus`, fired by both of
    /// those for `.tile`) keeps `CanvasState.lastActiveTileId` in lockstep with
    /// `activeSurface` so the scope and the visual/z-order selection can't
    /// drift. `acceptingExisting` skips re-acquiring first responder when the
    /// live responder is already inside the target tile (a content click that
    /// must not steal focus back to the tile root). Modal handling is unchanged.
    @discardableResult
    func enterScope(_ scope: FocusSurfaceID, reason: FocusRequest, acceptingExisting: Bool = false) -> Bool {
        if acceptingExisting {
            acceptExistingFocus(scope, reason: reason)
            return true
        }
        return requestFocus(scope, reason: reason)
    }

    func openModal(_ kind: FocusModalKind) {
        modalSnapshots[kind] = activeSurface
        _ = requestFocus(.modal(kind), reason: .modalOpened)
    }

    func closeModal(_ kind: FocusModalKind) {
        let snapshot = modalSnapshots.removeValue(forKey: kind) ?? nil
        let shouldRestoreSnapshot = !tileSpawnedDuringModal
        if modalSnapshots.isEmpty {
            tileSpawnedDuringModal = false
        }
        if shouldRestoreSnapshot, let snapshot {
            _ = requestFocus(snapshot, reason: .modalDismissed)
        }
        // A closed modal must never remain the active surface. With nothing to
        // restore (the modal opened over no scope), or a snapshot whose surface
        // left while it was up, the broker used to stay parked on the modal — and
        // the hold-⌥ leader refuses to arm over any modal, so Quick Jump was dead
        // until something else took focus (`--leader-modal-recovery-check`).
        if activeSurface == .modal(kind) {
            recoverToCanvas(reason: .modalDismissed)
            if activeSurface == .modal(kind) { activeSurface = nil }
        }
    }

    func applicationDidBecomeActive() {
        if let activeSurface {
            if case .modal = activeSurface {
                return
            }
            if adapters[activeSurface]?.acquireFocus(reason: .appActivated) == true {
                return
            }
        }
        for fallback in activationFallbackSurfaces?() ?? [] {
            if requestFocus(fallback, reason: .appActivated) {
                return
            }
        }
        recoverToCanvas(reason: .appActivated)
    }

    func applicationDidResignActive() {
        if let activeSurface {
            adapters[activeSurface]?.releaseFocus(reason: .recovery)
        }
    }

    func reservedShortcut(for event: NSEvent) -> ReservedShortcut? {
        ReservedShortcut.classify(keyCode: event.keyCode, modifiers: FocusKeyModifiers(event.modifierFlags), keymap: navKeymap)
    }

    func shouldSurfaceReceive(_ shortcut: ReservedShortcut, surface: FocusSurfaceID) -> Bool {
        if !modalSnapshots.isEmpty, activeSurface != surface {
            return false
        }
        return adapters[surface]?.canHandleReservedShortcut(shortcut) ?? false
    }

    @discardableResult
    func recoverFocus(candidates: [FocusSurfaceID], reason: FocusRequest) -> Bool {
        for candidate in candidates {
            if requestFocus(candidate, reason: reason) {
                return true
            }
        }
        return requestFocus(.canvas, reason: reason)
    }

    func recoverToCanvas(reason: FocusRequest) {
        _ = requestFocus(.canvas, reason: reason)
    }
}

private extension FocusKeyModifiers {
    init(_ flags: NSEvent.ModifierFlags) {
        var value: FocusKeyModifiers = []
        if flags.contains(.command) { value.insert(.command) }
        if flags.contains(.shift) { value.insert(.shift) }
        if flags.contains(.option) { value.insert(.option) }
        if flags.contains(.control) { value.insert(.control) }
        self = value
    }
}
