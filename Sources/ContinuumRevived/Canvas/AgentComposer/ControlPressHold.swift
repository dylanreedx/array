import AppKit

/// A press that holds from mouse-down to release, for controls whose action
/// runs on mouse-down. That action can hide, disable or remove the control, and
/// AppKit then sends it no mouse-up, so the owner cancels from those hooks too;
/// losing the app mid-press cancels here. (Losing KEY must not: a trigger's own
/// menu takes key while the button is still down.)
@MainActor
final class ControlPressHold: NSObject {
    /// Held down with the pointer over the control: what the owner paints.
    private(set) var isPressed = false
    private var isHeld = false
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(appResigned), name: NSApplication.didResignActiveNotification, object: nil)
    }

    func begin() {
        isHeld = true
        set(true)
    }

    /// Dragging off releases the look and dragging back restores it.
    func drag(_ event: NSEvent, in view: NSView) {
        guard isHeld else { return }
        set(view.bounds.contains(view.convert(event.locationInWindow, from: nil)))
    }

    /// The release, or anything that means no release will come.
    func end() {
        isHeld = false
        set(false)
    }

    private func set(_ pressed: Bool) {
        guard pressed != isPressed else { return }
        isPressed = pressed
        onChange()
    }

    @objc private func appResigned() { end() }
}
