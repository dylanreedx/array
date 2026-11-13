import AppKit
import QuartzCore

/// The motion every surface that rises out of the composer shares: the slash
/// menu today, and any `ChoicePopoverController` whose owner sets
/// `motion = .composer`.
///
/// The rule this type exists to keep: motion is paint, never state. A present,
/// a dismiss, a filter and a keyboard move all change the controller's model
/// synchronously; an animation only eases the pixels toward a state that is
/// already true. So typing never waits on a fade, and Return acts on the final
/// rows even while the open is still rising.
///
/// Reduce Motion keeps fades (they carry no movement) and drops the rise, the
/// highlight glide and the height ease.
@MainActor
enum ComposerPopoverMotion {
    static let openDuration: CFTimeInterval = 0.14
    static let closeDuration: CFTimeInterval = 0.09
    static let resizeDuration: CFTimeInterval = 0.12
    static let glideDuration: CFTimeInterval = 0.09
    /// How far the surface rises into place, in points.
    static let rise: CGFloat = 6

    /// QA override: nil follows the system setting.
    static var reduceMotionOverride: Bool?

    static var reducesMotion: Bool {
        reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Checks drive the real controllers with animation off by default so a
    /// timed panel never races a frame assertion; the motion witness turns it on.
    static var animationsEnabledInChecks = false

    static var animates: Bool {
        if !animationsEnabledInChecks, CommandLine.arguments.contains(where: { $0.hasSuffix("-check") }) {
            return false
        }
        return true
    }

    private static let easeOut = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)

    /// Fade the panel in and, unless motion is reduced, rise the surface into
    /// place. `placedBelow` says which way the panel opened from its anchor: a
    /// menu above the composer rises up, one below it drops down.
    static func animateOpen(panel: NSWindow, surface: NSView?, placedBelow: Bool) {
        guard animates else { panel.alphaValue = 1; return }
        panel.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = openDuration
            context.timingFunction = easeOut
            panel.animator().alphaValue = 1
        }
        guard !reducesMotion, let layer = surface?.layer else { return }
        let lift = CABasicAnimation(keyPath: "transform.translation.y")
        lift.fromValue = placedBelow ? rise : -rise
        lift.toValue = 0
        lift.duration = openDuration
        lift.timingFunction = easeOut
        layer.add(lift, forKey: "composerPopover.rise")
    }

    /// Fade out a panel the controller has ALREADY forgotten, then remove it.
    /// The caller detached its model first, so nothing reads this panel again.
    static func animateClose(panel: NSWindow, parent: NSWindow?) {
        let finish = {
            parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.alphaValue = 1
        }
        guard animates, panel.isVisible else { finish(); return }
        panel.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = closeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { MainActor.assumeIsolated(finish) })
    }

    /// Move the panel to `frame`: eased while open and motion is allowed,
    /// immediate otherwise. The panel's model frame is the target either way
    /// as far as the controller is concerned; it keeps `frame` itself.
    static func setFrame(_ frame: NSRect, of panel: NSWindow) {
        guard animates, !reducesMotion, panel.isVisible else {
            panel.setFrame(frame, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = resizeDuration
            context.timingFunction = easeOut
            context.allowsImplicitAnimation = true
            panel.animator().setFrame(frame, display: true)
        }
    }

    /// Slide the shared highlight layer to `frame`.
    static func glide(_ layer: CALayer, to frame: CGRect, animated: Bool) {
        CATransaction.begin()
        if animated, animates, !reducesMotion {
            CATransaction.setAnimationDuration(glideDuration)
            CATransaction.setAnimationTimingFunction(easeOut)
        } else {
            CATransaction.setDisableActions(true)
        }
        layer.frame = frame
        CATransaction.commit()
    }
}

/// How a `ChoicePopoverController` presents.
enum ChoicePopoverMotion: Equatable {
    /// Appears and disappears at once (every menu before the composer layer).
    case none
    /// The composer layer: rise and fade in, quick fade out, eased height.
    case composer
}
