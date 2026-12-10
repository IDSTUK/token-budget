// WidgetChrome — the shared look of every menu bar widget.
//
// Canonical copy: Shared/WidgetChrome.swift in the Widgets repo, whose widgets compile it
// directly. Apps in other repos keep a copy: run scripts/sync.sh there after editing this file.
// See DESIGN.md in the Widgets repo for the rules these views encode.

import AppKit
import ServiceManagement
import SwiftUI

// MARK: - Metrics

enum Chrome {
    static let width: CGFloat = 320
    static let padding: CGFloat = 14
    static let spacing: CGFloat = 12
    static let cornerRadius: CGFloat = 14
    static let rowCornerRadius: CGFloat = 6

    static let titleFont = Font.system(size: 13, weight: .semibold)
    static let bodyFont = Font.system(size: 13)
    static let sectionFont = Font.system(size: 11, weight: .semibold)
    static let captionFont = Font.system(size: 11)

    /// A template SF Symbol sized for the menu bar.
    static func menuBarSymbol(_ name: String, description: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        image?.isTemplate = true
        return image
    }

    /// Ink for the monochrome parts of a menu bar image that has colour in it, and so can't be
    /// a template: black or white at 85%, which matches the template icons beside it. Pass a
    /// lower opacity for faint parts such as bar tracks. Call it inside the image's drawing
    /// handler, where the current appearance is the menu bar's, and redraw the image when the
    /// button's `effectiveAppearance` changes. Don't use `labelColor` here: the menu bar
    /// resolves it to about 70%, which looks grey. Draw monochrome templates in opaque black;
    /// the menu bar lightens anything less.
    static func menuBarInk(opacity: CGFloat = 0.85) -> NSColor {
        let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return (dark ? NSColor.white : .black).withAlphaComponent(opacity)
    }

    static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? ProcessInfo.processInfo.processName
    }
}

// MARK: - Status panel

/// The dropdown every widget shows from its menu bar item: a borderless,
/// non-activating panel with rounded corners that hangs under the item, like
/// the system's own menu bar extras. Non-activating so opening it never takes
/// focus from the app you're working in.
///
/// On macOS 27 and later, clicks on the item arrive as an expanded-interface
/// session (`NSStatusItemExpandedInterfaceDelegate`): that is the only way the
/// menu bar draws the item's highlight now, as `button.highlight(_:)` no longer
/// shows it. Earlier systems use the button's target/action.
@MainActor
final class StatusPanel: NSObject, NSWindowDelegate {
    let statusItem: NSStatusItem
    /// Called just before the panel appears, e.g. to refresh data.
    var onOpen: (() -> Void)?
    /// Called just after the panel closes, e.g. to pause animations.
    var onClose: (() -> Void)?

    private let panel: KeyablePanel
    private var clickMonitor: Any?
    private var closedAt = Date.distantPast

    init<Content: View>(statusItem: NSStatusItem, @ViewBuilder content: () -> Content) {
        self.statusItem = statusItem
        let host = NSHostingController(rootView: PanelSurface(content: content()))
        host.sizingOptions = [.preferredContentSize]
        panel = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: Chrome.width, height: 200),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.contentViewController = host
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.close() }

        if #available(macOS 27, *) {
            statusItem.expandedInterfaceDelegate = self
        } else {
            statusItem.button?.target = self
            statusItem.button?.action = #selector(toggle)
        }
    }

    var isShown: Bool { panel.isVisible }

    @objc func toggle() {
        if panel.isVisible {
            close()
        } else if Date().timeIntervalSince(closedAt) > 0.25 {
            // The click that closed the panel (outside it) can also land on
            // the status item; don't reopen straight away.
            show()
        }
    }

    /// Opens the panel from code. On macOS 27 a click on the item opens it
    /// through the expanded-interface session instead, which also highlights the item.
    func show() {
        present()
    }

    func close() {
        if #available(macOS 27, *), let session = statusItem.expandedInterfaceSession {
            // Ends the menu bar's session; it then calls statusItemDidEndExpandedInterfaceSession.
            session.cancel()
        }
        dismiss()
    }

    private func present() {
        guard !panel.isVisible else { return }
        onOpen?()
        if let view = panel.contentViewController?.view {
            view.layoutSubtreeIfNeeded()
            // The window doesn't always take the hosting controller's preferred
            // size by itself, and then opens at 0×0. Apply it here.
            let preferred = panel.contentViewController!.preferredContentSize
            if preferred.width > 0, preferred.height > 0, panel.frame.size != preferred { panel.setContentSize(preferred) }
        }
        reposition()
        panel.makeKeyAndOrderFront(nil)
        if #unavailable(macOS 27) { statusItem.button?.highlight(true) }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    private func dismiss() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        closedAt = Date()
        if #unavailable(macOS 27) { statusItem.button?.highlight(false) }
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        onClose?()
    }

    /// The gap between the bottom of the menu bar and the top of the panel.
    static let gap: CGFloat = 4

    /// Hang the panel `gap` points under the menu bar, below the status item and kept on screen;
    /// the top edge stays put as the content grows or shrinks.
    ///
    /// Measured from the menu bar, not the item: on macOS 27 an item's window is as tall as its
    /// content, so its bottom edge sits a different distance above the menu bar's in every app.
    private func reposition() {
        guard let button = statusItem.button, let buttonWindow = button.window else { return }
        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        // The visible frame's top is the menu bar's bottom, unless the menu bar hides itself;
        // then fall back to the item.
        let menuBarBottom = min(anchor.minY, visible.maxY)
        let size = panel.frame.size
        let x = min(max(anchor.minX, visible.minX + 6), visible.maxX - size.width - 6)
        let y = menuBarBottom - size.height - Self.gap
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    func windowDidResize(_ notification: Notification) {
        if panel.isVisible { reposition() }
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
    }
}

@available(macOS 27, *)
extension StatusPanel: @preconcurrency NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin expandedInterfaceSession: NSStatusItemExpandedInterfaceSession) {
        if panel.isVisible {
            // Opened from code, so this click on the item means close.
            close()
        } else {
            present()
        }
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        dismiss()
    }
}

/// Borderless panels can't become key by default, which text fields and
/// keyboard shortcuts need. Accessory apps also have no Edit menu, so the
/// standard editing shortcuts are routed by hand.
private final class KeyablePanel: NSPanel {
    /// Esc. The owner closes the panel so it can tidy up after it.
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let key = event.charactersIgnoringModifiers {
            let action: Selector? = switch key {
            case "x": #selector(NSText.cut(_:))
            case "c": #selector(NSText.copy(_:))
            case "v": #selector(NSText.paste(_:))
            case "a": #selector(NSText.selectAll(_:))
            case "z": Selector(("undo:"))
            case "q": #selector(NSApplication.terminate(_:))
            default: nil
            }
            if let action, NSApp.sendAction(action, to: nil, from: self) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Width, padding, material and corner rounding shared by every panel.
private struct PanelSurface<Content: View>: View {
    let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Chrome.cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: Chrome.spacing) { content }
            .font(Chrome.bodyFont)
            .padding(Chrome.padding)
            .frame(width: Chrome.width, alignment: .leading)
            .background(MenuMaterial())
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MenuMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .menu
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - Building blocks

/// App name in bold, an optional one-line status under it, and an optional
/// control (usually the master switch) on the right.
struct PanelHeader<Accessory: View>: View {
    let title: String
    var status: String?
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(Chrome.titleFont)
                if let status {
                    Text(status).font(Chrome.captionFont).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            accessory
        }
    }
}

extension PanelHeader where Accessory == EmptyView {
    init(title: String, status: String? = nil) {
        self.init(title: title, status: status) { EmptyView() }
    }
}

/// The master on/off switch for a header.
struct MasterSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("", isOn: $isOn).toggleStyle(.switch).labelsHidden().controlSize(.small)
    }
}

struct SectionHeader: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title).font(Chrome.sectionFont).foregroundStyle(.secondary)
    }
}

/// An option with a switch on the right.
struct ToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    init(_ title: String, isOn: Binding<Bool>) { self.title = title; _isOn = isOn }

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Toggle("", isOn: $isOn).toggleStyle(.switch).labelsHidden().controlSize(.mini)
        }
    }
}

/// A labelled slider with its current value on the right.
struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let display: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(display).foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: $value, in: range).controlSize(.small)
        }
    }
}

/// An option chosen from a short list, shown as a pop-up on the right.
struct PickerRow<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(label: String, value: Value)]

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Picker("", selection: $selection) {
                ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .fixedSize()
        }
    }
}

/// A full-width, menu-item-like action with a hover highlight.
struct ActionRow: View {
    let title: String
    var shortcut: String?
    var isEnabled = true
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if let shortcut { Text(shortcut).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
                    .fill(hovering && isEnabled ? Color.primary.opacity(0.1) : .clear)
            )
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .foregroundStyle(isEnabled ? .primary : .tertiary)
        .padding(.horizontal, -6)
        .onHover { hovering = $0 }
    }
}

/// Something the user must do before the app can work, e.g. grant a permission.
struct Notice: View {
    let message: String
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(message).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Button(actionTitle, action: action).controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// "Launch at login" and "Quit <App>": the last two rows of every panel.
struct PanelFooter: View {
    @ObservedObject private var loginItem = LoginItem.shared

    var body: some View {
        Divider()
        ToggleRow("Launch at login", isOn: $loginItem.isEnabled)
        if let error = loginItem.error {
            Text(error).font(Chrome.captionFont).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        Divider()
        ActionRow(title: "Quit \(Chrome.appName)", shortcut: "⌘Q") { NSApp.terminate(nil) }
    }
}

// MARK: - Launch at login

@MainActor
final class LoginItem: ObservableObject {
    static let shared = LoginItem()

    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue, !syncing else { return }
            apply(isEnabled)
        }
    }
    @Published private(set) var error: String?
    private var syncing = false

    private init() {
        isEnabled = SMAppService.mainApp.status == .enabled
    }

    /// Every widget launches at login unless the user turns it off. Register
    /// once, on the first run, so turning it off sticks.
    func enableOnFirstRun() {
        let key = "chrome.loginItemInitialised"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        apply(true)
    }

    private func apply(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            error = nil
        } catch {
            self.error = "Couldn't change the login item: \(error.localizedDescription)"
        }
        // Reflect what macOS actually did without re-triggering didSet.
        syncing = true
        isEnabled = SMAppService.mainApp.status == .enabled
        syncing = false
    }
}
