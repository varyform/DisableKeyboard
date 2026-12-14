import Carbon.HIToolbox
import IOKit.hid
import SwiftUI

@main
struct DisableKeyboardApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

// Media/function-row keys (brightness, volume, play/pause, backlight) arrive as
// NX_SYSDEFINED events, which CGEventType has no case for.
private let systemDefinedEventType: UInt32 = 14
// NX_SUBTYPE_AUX_CONTROL_BUTTONS; other subtypes (e.g. 7, aux mouse buttons) must pass.
private let auxControlButtonsSubtype: Int16 = 8

// ⌃⌥⌘K toggles the lock. Matched inside the event tap rather than registered as a hotkey: the
// tap sees keystrokes first, so this still works while everything else is swallowed — e.g. when
// the display is off and the menu bar can't be clicked.
private let toggleKeyCode = Int64(kVK_ANSI_K)
private let toggleModifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
private let checkedModifiers: CGEventFlags = toggleModifiers.union(.maskShift)
private let toggleShortcutLabel = "⌃⌥⌘K"

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var isKeyboardDisabled = false
    var eventTap: CFMachPort?
    var banner: NSPanel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        if let button = statusItem?.button {
            button.image = NSImage(
                systemSymbolName: "keyboard", accessibilityDescription: "Keyboard Toggle")
            button.toolTip = "Toggle keyboard (\(toggleShortcutLabel))"
            button.action = #selector(statusItemClicked)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        // Installed up front so the shortcut can lock the keyboard too, not only unlock it.
        installEventTap()
        updateIcon()
    }

    @objc func statusItemClicked() {
        guard let event = NSApp.currentEvent,
            event.type == .rightMouseUp || event.modifierFlags.contains(.control)
        else {
            toggleKeyboard()
            return
        }
        // Set only for this click, so a left click keeps toggling instead of opening the menu.
        let menu = NSMenu()
        menu.addItem(
            withTitle: "Quit DisableKeyboard", action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q")
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    func toggleKeyboard() {
        guard eventTap != nil || installEventTap() else {
            requestAccess()
            return
        }
        isKeyboardDisabled.toggle()
        if isKeyboardDisabled { Touchscreen.lock() } else { Touchscreen.unlock() }
        updateIcon()
        updateBanner()
    }

    @discardableResult
    func installEventTap() -> Bool {
        let eventMask =
            (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << systemDefinedEventType)

        guard
            let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: CGEventMask(eventMask),
                callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
                    let delegate = Unmanaged<AppDelegate>.fromOpaque(refcon!).takeUnretainedValue()
                    // The tap's run loop source is on the main run loop.
                    return MainActor.assumeIsolated { delegate.handle(type, event) }
                },
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            )
        else {
            return false
        }

        eventTap = tap
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let passThrough = Unmanaged.passUnretained(event)

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // A permanent tap must survive these, or the shortcut silently stops working.
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return passThrough
        }

        if type == .keyDown || type == .keyUp, isToggleShortcut(event) {
            if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                toggleKeyboard()
            }
            return nil
        }

        guard isKeyboardDisabled else { return passThrough }

        if type.rawValue == systemDefinedEventType,
            NSEvent(cgEvent: event)?.subtype.rawValue != auxControlButtonsSubtype
        {
            return passThrough
        }
        return nil
    }

    func isToggleShortcut(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.keyboardEventKeycode) == toggleKeyCode
            && event.flags.intersection(checkedModifiers) == toggleModifiers
    }

    func updateIcon() {
        if let button = statusItem?.button {
            let symbolName = isKeyboardDisabled ? "keyboard.fill" : "keyboard"
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        }
    }

    // A centred banner while locked, so whoever's at the keyboard knows why it's dead and how
    // to get it back. It ignores the mouse, so it never gets in the way of anything underneath.
    func updateBanner() {
        guard isKeyboardDisabled else {
            banner?.orderOut(nil)
            banner = nil
            return
        }
        guard banner == nil, let screen = NSScreen.main else { return }

        let content = NSHostingView(rootView: LockBanner(shortcut: toggleShortcutLabel))
        let size = content.fittingSize
        let panel = NSPanel(
            contentRect: NSRect(
                x: screen.frame.midX - size.width / 2, y: screen.frame.midY - size.height / 2,
                width: size.width, height: size.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = content
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        // Above full-screen apps and video, on every Space.
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.orderFrontRegardless()
        banner = panel
    }

    // Blocking keys takes Accessibility plus the right to post events. Before macOS 27.3 the AX
    // prompt covers both. From 27.3 that right sits under System & App Protection Override, which
    // no API can request: the app has to be added there by hand.
    func requestAccess() {
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0))
        else {
            let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            AXIsProcessTrustedWithOptions(prompt as CFDictionary)
            return
        }

        let alert = NSAlert()
        alert.messageText = "Allow DisableKeyboard to block keys"
        alert.informativeText = """
            In System Settings › Privacy & Security › System & App Protection Override, click +, \
            choose DisableKeyboard and pick Override System Protections (not Choose Apps). \
            Then quit DisableKeyboard and open it again.
            """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn,
            // Lands on System & App Protection Override on 27.3; not a documented contract.
            let url = URL(
                string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        {
            NSWorkspace.shared.open(url)
        }
    }
}

struct LockBanner: View {
    let shortcut: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock.fill")
                .font(.system(size: 40, weight: .medium))
            Text("Keyboard locked")
                .font(.title.bold())
            Text("Press \(shortcut) to unlock")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 48)
        .padding(.vertical, 32)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        // Room for the glass's own shadow inside the borderless panel.
        .padding(24)
    }
}

// The built-in touchscreen of PROLED MacBook Pros never reaches event taps, and the switch behind
// Settings' Ignore Touch Gestures is reserved for Apple's own services. Opening the touchscreen's
// HID device exclusively ("seizing" it) keeps its touches from the system instead, and the kernel
// gives the device back when the app quits or crashes, so a lock can't outlive the app.
@MainActor
enum Touchscreen {
    private static var manager: IOHIDManager?

    static func lock() {
        guard manager == nil else { return }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // A digitizer (usage page 0x0D) that is a touch screen (usage 0x04). Macs without one
        // match nothing, which is fine.
        IOHIDManagerSetDeviceMatching(
            manager, [kIOHIDPrimaryUsagePageKey: 0x0D, kIOHIDPrimaryUsageKey: 0x04] as CFDictionary)
        // Scheduled, the manager also seizes a touchscreen that reappears mid-lock (after sleep).
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        self.manager = manager
    }

    static func unlock() {
        guard let manager else { return }
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerUnscheduleFromRunLoop(
            manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        self.manager = nil
    }
}
