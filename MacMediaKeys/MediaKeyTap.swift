import Cocoa
import CoreGraphics

// Media key codes from IOKit/hidsystem/ev_keymap.h
enum MediaKey: Int32 {
    case play = 16        // NX_KEYTYPE_PLAY
    case next = 17        // NX_KEYTYPE_NEXT
    case previous = 18    // NX_KEYTYPE_PREVIOUS
    case fast = 19        // NX_KEYTYPE_FAST
    case rewind = 20      // NX_KEYTYPE_REWIND
}

protocol MediaKeyTapDelegate: AnyObject {
    func mediaKeyTap(_ tap: MediaKeyTap, receivedKey key: MediaKey)
    /// Fires on the main queue when the configured bypass modifier goes down
    /// or comes back up, so routing can be disarmed ahead of the media key.
    func mediaKeyTap(_ tap: MediaKeyTap, bypassKeyHeld held: Bool)
}

class MediaKeyTap {
    weak var delegate: MediaKeyTapDelegate?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    /// Which tap point we actually got ("HID" or "session"). Surfaced in
    /// Copy Debug Info, since the two behave differently with respect to rcd.
    private(set) var activeTapLocation: String?

    /// When the selected app can't be driven by AppleScript, we have no way to
    /// deliver next/previous to it ourselves — synthetic keys reach nothing,
    /// because such players listen only for the media key itself. Consuming
    /// those keys would silently break track navigation, so we let them pass
    /// through to the app's own listener instead.
    ///
    /// Play/pause is deliberately excluded: we *can* deliver that (the web
    /// player responds to a spacebar), and it's the only key that ever
    /// double-toggled, so it stays consumed.
    var passThroughTrackKeys: Bool = false

    /// Modifier that, held with a media key, makes us pass that press through
    /// untouched instead of forwarding it. `.none` disables the bypass.
    var bypassModifier: BypassModifier = .default

    // Last bypass-modifier state reported to the delegate, so only
    // transitions are surfaced (flagsChanged fires for every modifier).
    private var bypassKeyHeld = false

    // Key codes whose key-down we passed through because the bypass modifier
    // was held. The matching key-up must follow the same path even if the
    // modifier was released in between — the system should never see half
    // a keypress, and neither should the selected app.
    private var bypassedKeyDowns: Set<Int32> = []

    // Diagnostics: a key-up with no preceding key-down for the same key means
    // something upstream (rcd/mediaremoted, or a disabled tap) swallowed the
    // key-down. On the machine where the double-toggle reproduces this
    // coincided with the bug; on other machines it occurs harmlessly, so it's
    // logged as an observation to correlate against, not a diagnosis.
    private var sawKeyDown: [Int32: Date] = [:]
    private static let keyDownPairingWindow: TimeInterval = 2.0

    init() {}

    deinit {
        stop()
    }

    // MARK: - Accessibility Permission

    static func checkAccessibilityPermission() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func isAccessibilityEnabled() -> Bool {
        return AXIsProcessTrusted()
    }

    // MARK: - Event Tap Management

    func start() -> Bool {
        let trusted = Self.isAccessibilityEnabled()
        NSLog("MediaKeyTap: Accessibility trusted = \(trusted)")

        guard trusted else {
            NSLog("MediaKeyTap: Accessibility permission not granted")
            return false
        }

        // Create event tap for system-defined events (which include media keys)
        // NX_SYSDEFINED = 14, this is where media keys come through
        // Also watch modifier changes, so the bypass modifier going down can
        // disarm routing before the media key that follows it arrives.
        let eventMask: CGEventMask = CGEventMask(1 << 14)  // NX_SYSDEFINED events
            | CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        NSLog("MediaKeyTap: Creating event tap with mask: \(eventMask)")

        // Use a static callback that will call our instance method
        let callback: CGEventTapCallBack = { proxy, type, event, refcon in
            guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<MediaKeyTap>.fromOpaque(refcon).takeUnretainedValue()
            return tap.handleEvent(proxy: proxy, type: type, event: event)
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()

        // Tap at the HID level rather than the session level.
        //
        // `rcd`/`mediaremoted` consumes the media-key *key-down* before a
        // session-level tap sees it whenever it considers another app to be
        // the Now Playing target — and it delivers that key-down natively to
        // that app, which is the second toggle in the double-toggle bug. An
        // app actually producing audio outranks our metadata-only Now Playing
        // claim no matter how often we refresh it, so we cannot reliably win
        // that arbitration; instead we intercept ahead of it. `cghidEventTap`
        // is the earliest CGEvent tap point, before the session-level
        // dispatch rcd participates in.
        //
        // Fall back to the session tap if the HID tap can't be created, so a
        // permissions edge case degrades to the old behavior instead of
        // leaving the app with no tap at all.
        for location in [CGEventTapLocation.cghidEventTap, .cgSessionEventTap] {
            eventTap = CGEvent.tapCreate(
                tap: location,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: CGEventMask(eventMask),
                callback: callback,
                userInfo: refcon
            )
            if eventTap != nil {
                activeTapLocation = (location == .cghidEventTap) ? "HID" : "session"
                break
            }
            NSLog("MediaKeyTap: tapCreate failed at \(location == .cghidEventTap ? "HID" : "session") level")
        }

        guard let eventTap = eventTap else {
            NSLog("MediaKeyTap: Failed to create event tap. CGEvent.tapCreate returned nil.")
            NSLog("MediaKeyTap: This usually means accessibility permission is not granted or the app needs to be re-authorized.")
            return false
        }
        debugLog("CGEventTap created at \(activeTapLocation ?? "unknown") level")

        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)

        guard let runLoopSource = runLoopSource else {
            print("Failed to create run loop source")
            return false
        }

        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)

        NSLog("MediaKeyTap: Event tap enabled and added to run loop")
        return true
    }

    func stop() {
        if let eventTap = eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }

        if let runLoopSource = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        }

        eventTap = nil
        runLoopSource = nil
    }

    // MARK: - Event Handling

    private func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Handle tap disabled events (re-enable if needed).
        //
        // `tapDisabledByTimeout` means the window server decided our callback
        // was too slow — while disabled we silently miss key-downs, which is
        // one way the double-toggle bug reappears. Log it: this failure was
        // previously invisible.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let reason = (type == .tapDisabledByTimeout) ? "timeout" : "user input"
            debugLog("CGEventTap DISABLED by \(reason) — re-enabling")
            if let eventTap = eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .flagsChanged {
            trackBypassModifier(flags: event.flags)
            return Unmanaged.passUnretained(event)
        }

        // Convert to NSEvent to check for media keys
        guard let nsEvent = NSEvent(cgEvent: event) else {
            return Unmanaged.passUnretained(event)
        }

        // Media keys come as system-defined events with subtype 8
        guard nsEvent.type == .systemDefined,
              nsEvent.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }

        // Extract key code and key state from data1
        let data1 = nsEvent.data1
        let keyCode = Int32((data1 & 0xFFFF0000) >> 16)
        let keyFlags = data1 & 0x0000FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        let keyRepeat = keyFlags & 0x1

        // Check if it's a media key we care about
        guard let key = MediaKey(rawValue: keyCode) else {
            return Unmanaged.passUnretained(event)
        }

        // Bypass: the user is holding the configured modifier, so this press
        // is meant for whatever macOS would route it to natively. Pass it
        // through with the modifier stripped — apps that listen for the raw
        // media key (Electron players) match a plain press, not a chord —
        // and don't forward it ourselves. The delegate already withdrew our
        // Now Playing claim when the modifier went down, so rcd won't bounce
        // the press back to us.
        if shouldBypass(keyCode: keyCode, keyState: keyState) {
            if keyState == 0xA {
                debugLog("CGEventTap bypassing \(key) — \(bypassModifier.rawValue) key held, passing through to system")
            }
            sawKeyDown[keyCode] = nil
            if let flag = bypassModifier.eventFlag {
                event.flags.remove(flag)
            }
            return Unmanaged.passUnretained(event)
        }

        // Track navigation for an app we can't drive: stay out of the way
        // entirely so the app's own media-key listener receives it.
        if passThroughTrackKeys, key != .play {
            if keyState == 0xA {
                debugLog("CGEventTap passing through \(key) — target app handles media keys itself")
            }
            return Unmanaged.passUnretained(event)
        }

        // Key states: 0xA = key down, 0xB = key up
        // We MUST consume BOTH to prevent the system from seeing a complete keypress
        // which would trigger mediaremoted to launch Apple Music
        //
        // On macOS 26+, rcd may consume key-down events before our tap sees them,
        // but key-up events still come through. So we notify delegate on BOTH
        // key-down and key-up (dedup in AppDelegate prevents double-firing).

        if keyState == 0xA {
            // Key down event
            if keyRepeat == 0 {
                if let mediaKey = MediaKey(rawValue: keyCode) {
                    debugLog("CGEventTap key-down keyCode=\(keyCode) key=\(mediaKey)")
                    sawKeyDown[keyCode] = Date()
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self else { return }
                        self.delegate?.mediaKeyTap(self, receivedKey: mediaKey)
                    }
                }
            }
            // Consume key down
            return nil
        } else if keyState == 0xB {
            // Key up event - also notify delegate as fallback
            // (on macOS 26+, key-down may be consumed by rcd before reaching us)
            if let mediaKey = MediaKey(rawValue: keyCode) {
                let pairedDown = sawKeyDown[keyCode].map {
                    Date().timeIntervalSince($0) <= Self.keyDownPairingWindow
                } ?? false
                sawKeyDown[keyCode] = nil

                if pairedDown {
                    debugLog("CGEventTap key-up keyCode=\(keyCode) key=\(mediaKey)")
                } else {
                    // Something upstream (rcd/mediaremoted) consumed the
                    // key-down before our tap saw it. Whether that upstream
                    // handler also actioned the key on another app varies by
                    // machine, so this is recorded as a fact, not a verdict.
                    debugLog("CGEventTap key-up keyCode=\(keyCode) key=\(mediaKey) — no preceding key-down (consumed upstream)")
                }

                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.delegate?.mediaKeyTap(self, receivedKey: mediaKey)
                }
            }
            return nil
        }

        // Pass through other events
        return Unmanaged.passUnretained(event)
    }

    // MARK: - Bypass Modifier

    private func isBypassModifierHeld(flags: CGEventFlags) -> Bool {
        guard let flag = bypassModifier.eventFlag else { return false }
        return flags.contains(flag)
    }

    /// Reports bypass-modifier transitions to the delegate. Called for every
    /// flagsChanged event, so it must stay cheap — a mask test and a compare.
    private func trackBypassModifier(flags: CGEventFlags) {
        let held = isBypassModifierHeld(flags: flags)
        guard held != bypassKeyHeld else { return }
        bypassKeyHeld = held
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.mediaKeyTap(self, bypassKeyHeld: held)
        }
    }

    /// Decides on key-down whether this press is bypassed, and makes the
    /// matching key-up follow the same decision. Reads the live session
    /// modifier state as well as the tracked one, so detection doesn't hinge
    /// on the HID-level system-defined event carrying flags itself.
    private func shouldBypass(keyCode: Int32, keyState: Int) -> Bool {
        guard bypassModifier != .none else { return false }

        if keyState == 0xA {
            let held = bypassKeyHeld
                || isBypassModifierHeld(flags: CGEventSource.flagsState(.combinedSessionState))
            if held {
                bypassedKeyDowns.insert(keyCode)
            } else {
                bypassedKeyDowns.remove(keyCode)
            }
            return held
        }

        if keyState == 0xB {
            return bypassedKeyDowns.remove(keyCode) != nil
        }

        return false
    }
}
