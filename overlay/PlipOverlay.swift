// Plip Overlay: Plip floating above every window on your Mac.
//
// The plip-pet plugin writes what Plip feels to ~/.plip (see hooks/overlay.ts);
// this app reads it twice a second and draws the plugin's own animated SVG in a
// small transparent panel. Drag Plip anywhere, click to open Claude,
// Option-click to pet, right-click for options. Hovering also shows the ask
// bar: type, or dictate, a message to Claude, whose answer shows in a bubble
// over Plip. Built and installed by overlay/install.sh.

import AppKit
import AVFoundation
import Speech
import WebKit

let plipDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".plip")
let sessionsDir = plipDir.appendingPathComponent("sessions")
let spritesDir = plipDir.appendingPathComponent("sprites")
let inboxDir = plipDir.appendingPathComponent("inbox")

/// Plip's width in points for each size the right-click menu offers.
let sizes: [(name: String, width: CGFloat)] = [("Tiny", 48), ("Small", 72), ("Medium", 104), ("Large", 142)]
let defaultWidth: CGFloat = 72

/// Just room for Plip (its art is 40 x 44) and a little shadow.
func panelFrameSize(for width: CGFloat) -> NSSize {
    NSSize(width: width + 16, height: (width * 1.1 + 16).rounded())
}
let freshFor: TimeInterval = 90       // a session writes at least every 30 s
let forgetAfter: TimeInterval = 86_400 // a crashed session's file is cleared after a day
/// A pet from the menu, where the pointer isn't on Plip, shows hearts this long.
let lovedFor: TimeInterval = 1.5
/// Plip cheers (or frowns) this long when Claude's answer to a chat comes in.
let chatReactionFor: TimeInterval = 4
/// Hearts show for as long as the pointer is on Plip, but a pet counts once
/// per visit: a pointer that wobbles out and back in within this long is the
/// same visit.
let hoverPetCooldown: TimeInterval = 5
/// Plip appearing under a resting pointer at login isn't a pet.
let launchGrace: TimeInterval = 2
let claudeBundleID = "com.anthropic.claudefordesktop"
let musicBundleID = "com.apple.Music"
/// While the music plays, Plip switches to another dance this often.
let danceEvery: ClosedRange<TimeInterval> = 10...15
/// Apple Music announces every play, pause and stop on these (the second is
/// the name it kept from iTunes); listening needs no permission.
let musicNotifications = ["com.apple.Music.playerInfo", "com.apple.iTunes.playerInfo"]

struct SessionState: Decodable {
    let mood: String
    let updatedAt: Double // ms since the epoch
}

// MARK: - reading the plugin's state

func readSessions(now: Date) -> [SessionState] {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: sessionsDir.path) else { return [] }
    var fresh: [SessionState] = []
    for name in names where name.hasSuffix(".json") {
        let url = sessionsDir.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(SessionState.self, from: data) else { continue }
        let age = now.timeIntervalSince1970 - s.updatedAt / 1000
        if age > forgetAfter { try? fm.removeItem(at: url); continue }
        if age <= freshFor { fresh.append(s) }
    }
    return fresh
}

/// One Plip for every open session: a fresh reaction (happy, sad, loved) wins,
/// then any session at work, then whatever the latest session feels.
func combine(_ sessions: [SessionState]) -> String {
    guard let latest = sessions.max(by: { $0.updatedAt < $1.updatedAt }) else { return "sleepy" }
    if ["happy", "sad", "loved"].contains(latest.mood) { return latest.mood }
    if sessions.contains(where: { $0.mood == "working" }) { return "working" }
    return latest.mood
}

func sprite(_ mood: String) -> String? {
    try? String(contentsOf: spritesDir.appendingPathComponent("\(mood).svg"), encoding: .utf8)
}

func jsString(_ s: String) -> String {
    let data = try! JSONSerialization.data(withJSONObject: [s], options: [])
    return String(String(data: data, encoding: .utf8)!.dropFirst().dropLast())
}

// MARK: - the page Plip is drawn in

let page = """
<!doctype html><html><head><meta charset="utf-8"><style>
  html, body { margin: 0; height: 100%; background: transparent; overflow: hidden;
    -webkit-user-select: none; cursor: grab; }
  #plip { position: absolute; inset: 0; display: flex; align-items: flex-end; justify-content: center;
    padding-bottom: 6px; }
  #plip svg { width: var(--w, 72px); height: auto; display: block; filter: drop-shadow(0 2px 3px rgba(0,0,0,.18)); }
  #plip .none { font-size: calc(var(--w, 72px) * .8); line-height: 1; }
</style></head><body><div id="plip"></div><script>
  function size(w) { document.documentElement.style.setProperty('--w', w + 'px') }
  function draw(svg) { document.getElementById('plip').innerHTML = svg || '<div class="none">💧</div>' }
</script></body></html>
"""

// MARK: - the panel

/// Sits over the web view and takes every mouse event: hover to pet, drag to
/// move, click to open Claude, Option-click to pet, right-click for the menu.
final class Handle: NSView {
    var onClick: () -> Void = {}
    var onPet: () -> Void = {}
    var onMoved: () -> Void = {}
    var onDragged: () -> Void = {}
    var onHover: (Bool) -> Void = { _ in }
    var onPress: () -> Void = {}
    var makeMenu: () -> NSMenu = { NSMenu() }
    private var downAt: NSPoint?
    private var origin: NSPoint = .zero
    private var didDrag = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onHover(true) }
    override func mouseExited(with event: NSEvent) { onHover(false) }

    override func mouseDown(with event: NSEvent) {
        onPress()
        downAt = NSEvent.mouseLocation
        origin = window?.frame.origin ?? .zero
        didDrag = false
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = downAt, let window else { return }
        let now = NSEvent.mouseLocation
        let dx = now.x - start.x, dy = now.y - start.y
        if !didDrag && hypot(dx, dy) < 3 { return }
        didDrag = true
        window.setFrameOrigin(NSPoint(x: origin.x + dx, y: origin.y + dy))
        onDragged()
    }

    override func mouseUp(with event: NSEvent) {
        NSCursor.pop()
        if didDrag { onMoved() }
        else if event.modifierFlags.contains(.option) { onPet() }
        else { onClick() }
        downAt = nil
    }

    override func rightMouseDown(with event: NSEvent) {
        onPress()
        NSMenu.popUpContextMenu(makeMenu(), with: event, for: self)
    }
}

// MARK: - the ask bar

/// The ask bar: a small dark bar that shows while the pointer is on Plip.
/// Compose opens a text field, the waveform dictates into it, and Return
/// sends the message to Claude in the background (see ChatEngine); the
/// answer shows in a bubble over Plip (ChatBubble).
let barHeight: CGFloat = 40
let barRadius: CGFloat = 13
let collapsedBarWidth: CGFloat = 92
let expandedBarWidth: CGFloat = 320

/// Takes keystrokes without bringing Plip's app to the front, so whatever you
/// were in keeps focus once the bar closes.
final class BarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Drawn rather than set on a layer, so `--bar-snapshot` captures it too.
final class BarBackground: NSView {
    /// The pointer arriving on the bar itself (say, while it fades) keeps it.
    var onEnter: () -> Void = {}
    var onExit: () -> Void = {}
    var onClick: (() -> Void)?
    var radius = barRadius
    var fill = NSColor(srgbRed: 0.165, green: 0.165, blue: 0.17, alpha: 0.96)
    /// The shape drawn, when it's smaller than the view (the bubble leaves
    /// room for its ×).
    var pill: NSRect?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { onEnter() }
    override func mouseExited(with event: NSEvent) { onExit() }
    override func mouseUp(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        let r = min(radius, (pill ?? bounds).height / 2)
        let path = NSBezierPath(roundedRect: (pill ?? bounds).insetBy(dx: 0.5, dy: 0.5), xRadius: r, yRadius: r)
        fill.setFill()
        path.fill()
        NSColor(white: 1, alpha: 0.10).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// An icon button with a soft highlight under the pointer, and while lit.
final class BarButton: NSButton {
    var isLit = false {
        didSet {
            needsDisplay = true
            layer?.removeAnimation(forKey: "pulse")
            guard isLit else { return }
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = 0.45
            pulse.duration = 0.6
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            layer?.add(pulse, forKey: "pulse")
        }
    }
    private var isHovered = false { didSet { needsDisplay = true } }
    /// The round send button is its own highlight.
    var showsHighlight = true
    /// A soft circle behind it, brighter under the pointer (the bubble's ↩).
    var isRound = false

    /// `palette` colours a symbol's layers (say, a white arrow on a blue circle)
    /// in place of the usual light tint.
    init(symbol: String, label: String, pointSize: CGFloat = 16, palette: [NSColor]? = nil, target: AnyObject, action: Selector) {
        super.init(frame: .zero)
        var config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        if let palette { config = config.applying(NSImage.SymbolConfiguration(paletteColors: palette)) }
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?.withSymbolConfiguration(config)
        imagePosition = .imageOnly
        isBordered = false
        contentTintColor = palette == nil ? NSColor(white: 0.92, alpha: 1) : nil
        toolTip = label
        wantsLayer = true
        self.target = target
        self.action = action
    }
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func draw(_ dirtyRect: NSRect) {
        if isRound {
            NSColor(white: 1, alpha: isHovered ? 0.2 : 0.1).setFill()
            NSBezierPath(ovalIn: bounds.insetBy(dx: 2, dy: 2)).fill()
        } else if showsHighlight && (isHovered || isLit) {
            NSColor(white: 1, alpha: isLit ? 0.16 : 0.10).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
        super.draw(dirtyRect)
    }
}

/// Speech to text for the ask bar, done on this Mac: audio never leaves it.
/// Stops by itself after a short pause.
final class Dictation {
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var pauseTimer: Timer?
    private(set) var isRunning = false
    var onText: (String) -> Void = { _ in }
    var onStop: () -> Void = {}
    var onError: (String) -> Void = { _ in }

    /// Asks for speech recognition and the microphone the first time.
    func start() {
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized else {
                    return self.onError("Allow Speech Recognition for Plip Overlay in System Settings")
                }
                AVCaptureDevice.requestAccess(for: .audio) { isAllowed in
                    DispatchQueue.main.async {
                        guard isAllowed else { return self.onError("Allow the Microphone for Plip Overlay in System Settings") }
                        self.begin()
                    }
                }
            }
        }
    }

    private func begin() {
        guard !isRunning else { return }
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            return onError("Dictation isn't available right now")
        }
        guard recognizer.supportsOnDeviceRecognition else {
            return onError("On-device dictation isn't available for your language")
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { return onError("No microphone found") }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            return onError("Couldn't start the microphone")
        }
        self.request = request
        isRunning = true
        stopAfterPause(8) // longer at first: nothing said yet
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                // A finished dictation's last words still count; an older one's don't.
                guard let self, self.request === request else { return }
                if let result {
                    self.onText(result.bestTranscription.formattedString)
                    if self.isRunning { self.stopAfterPause(2) }
                    if result.isFinal { self.stop() }
                } else if error != nil {
                    self.stop()
                }
            }
        }
    }

    private func stopAfterPause(_ seconds: TimeInterval) {
        pauseTimer?.invalidate()
        pauseTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.stop() }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        pauseTimer?.invalidate()
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.finish()
        onStop()
    }
}

final class AskBar: NSObject, NSTextFieldDelegate {
    let panel = BarPanel(contentRect: NSRect(x: 0, y: 0, width: collapsedBarWidth, height: barHeight),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let background = BarBackground()
    lazy var composeButton = BarButton(symbol: "square.and.pencil", label: "New chat with Claude", target: self, action: #selector(compose))
    lazy var voiceButton = BarButton(symbol: "waveform", label: "Dictate", target: self, action: #selector(toggleVoice))
    lazy var chatButton = BarButton(symbol: "chevron.up", label: "Show the conversation", pointSize: 13,
                                    target: self, action: #selector(showChat))
    lazy var sendButton = BarButton(symbol: "arrow.up.circle.fill", label: "Send", pointSize: 22,
                                    palette: [.white, .controlAccentColor], target: self, action: #selector(send))
    let divider = NSView()
    let field = NSTextField()
    let dictation = Dictation()
    /// Plip's frame, which the bar sits under (or over, near the screen's bottom).
    var anchor: () -> NSRect = { .zero }
    /// Sends a message, starting a new chat.
    var onSend: (String) -> Void = { _ in }
    /// Whether there's a conversation to show (the ^ button appears).
    var hasChat: () -> Bool = { false }
    var onShowChat: () -> Void = {}
    private(set) var isComposing = false
    var isShown: Bool { panel.isVisible }
    /// Text typed but not sent comes back the next time the bar opens.
    private var draft = ""
    private var prefix = ""
    private var lastInsideAt = Date()
    private var hoverTimer: Timer?
    /// The app you were in, which gets the keyboard back when the bar closes.
    private var previousApp: NSRunningApplication?
    /// Bumped by every show and hide, so a fade-out that a new hover
    /// interrupted doesn't take the bar away when it finishes.
    private var fadeGeneration = 0

    override init() {
        super.init()
        configureFloating(panel)

        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor(white: 1, alpha: 0.16).cgColor
        sendButton.showsHighlight = false

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = .white
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self

        background.frame = panel.contentLayoutRect
        for v in [divider, composeButton, voiceButton, chatButton, field, sendButton] as [NSView] { background.addSubview(v) }
        panel.contentView = background
        background.onEnter = { [weak self] in
            guard let self, self.panel.isVisible else { return }
            self.show()
        }

        dictation.onText = { [weak self] words in
            guard let self else { return }
            self.field.stringValue = self.prefix.isEmpty ? words : "\(self.prefix) \(words)"
            self.field.currentEditor()?.moveToEndOfDocument(nil)
            self.updateSend()
        }
        dictation.onStop = { [weak self] in self?.voiceButton.isLit = false }
        dictation.onError = { [weak self] message in
            self?.voiceButton.isLit = false
            self?.setPlaceholder(message)
            NSSound.beep()
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            // Clicking anywhere else closes the bar; the draft stays.
            guard let self, !self.dictation.isRunning else { return }
            self.hide()
        }
        layout()
    }

    private let placeholder = "Start new chat"

    private func setPlaceholder(_ text: String) {
        field.placeholderAttributedString = NSAttributedString(string: text, attributes: [
            .foregroundColor: NSColor(white: 1, alpha: 0.45), .font: NSFont.systemFont(ofSize: 13),
        ])
    }

    /// Two icons (three with a conversation going), or a pill with the text
    /// field, dictate and send.
    private func layout() {
        let showsChat = !isComposing && hasChat()
        let width = isComposing ? expandedBarWidth : collapsedBarWidth + (showsChat ? 34 : 0)
        background.frame = NSRect(x: 0, y: 0, width: width, height: barHeight)
        background.radius = isComposing ? barHeight / 2 : barRadius
        divider.isHidden = isComposing
        composeButton.isHidden = isComposing
        chatButton.isHidden = !showsChat
        field.isHidden = !isComposing
        sendButton.isHidden = !isComposing
        if isComposing {
            sendButton.frame = NSRect(x: width - 37, y: 4, width: 32, height: 32)
            voiceButton.frame = NSRect(x: sendButton.frame.minX - 38, y: 5, width: 36, height: 30)
            field.frame = NSRect(x: 18, y: 11, width: voiceButton.frame.minX - 24, height: 18)
        } else {
            composeButton.frame = NSRect(x: 6, y: 5, width: 36, height: 30)
            divider.frame = NSRect(x: 45.5, y: 11, width: 1, height: 18)
            voiceButton.frame = NSRect(x: 50, y: 5, width: 36, height: 30)
            chatButton.frame = NSRect(x: 88, y: 5, width: 32, height: 30)
        }
        background.needsDisplay = true
        place()
    }

    /// True when there's no room under Plip, so the bar goes over it.
    static func sitsAbove(_ plip: NSRect) -> Bool {
        plip.minY + 2 - barHeight < screenFor(plip).visibleFrame.minY + 4
    }

    /// Centred under Plip, or over it when there's no room below, and kept on
    /// screen.
    func place() {
        let plip = anchor()
        let width = background.frame.width
        let visible = screenFor(plip).visibleFrame
        // Plip's art sits 6 points above the panel's bottom and 10 below its top.
        let y = AskBar.sitsAbove(plip) ? plip.maxY - 6 : plip.minY + 2 - barHeight
        let x = min(max(plip.midX - width / 2, visible.minX + 4), visible.maxX - width - 4)
        panel.setFrame(NSRect(x: x, y: y, width: width, height: barHeight), display: true)
        panel.invalidateShadow()
    }

    func show() {
        lastInsideAt = Date()
        hoverTimer?.invalidate()
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.checkPointer() }
        fadeGeneration += 1 // cancels a fade-out in progress
        if !panel.isVisible {
            layout()
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }
        // Also brings back a bar that was part-way through fading out.
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
    }

    /// The bar stays while the pointer is on Plip, the bar or the gap between
    /// them, or while you're typing.
    private func checkPointer() {
        let area = anchor().union(panel.frame).insetBy(dx: -6, dy: -6)
        if NSMouseInRect(NSEvent.mouseLocation, area, false) { lastInsideAt = Date(); return }
        if !isComposing && Date().timeIntervalSince(lastInsideAt) > 0.45 { hide() }
    }

    func hide() {
        // Typing makes Plip the active app; closing the bar hands the keyboard back.
        if NSApp.isActive, let app = previousApp, !app.isTerminated { app.activate() }
        previousApp = nil
        hoverTimer?.invalidate()
        hoverTimer = nil
        dictation.stop()
        if isComposing { draft = field.stringValue }
        isComposing = false
        fadeGeneration += 1
        let generation = fadeGeneration
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.12; panel.animator().alphaValue = 0 }) { [weak self] in
            guard let self, self.fadeGeneration == generation else { return } // shown again meanwhile
            self.panel.orderOut(nil)
            self.layout()
        }
    }

    /// Opens the text field for a new chat.
    @objc func compose() {
        show()
        guard !isComposing else { return }
        isComposing = true
        field.stringValue = draft
        setPlaceholder(placeholder)
        updateSend()
        layout()
        let front = NSWorkspace.shared.frontmostApplication
        if front != .current { previousApp = front }
        panel.makeKey()
        panel.makeFirstResponder(field)
        (field.currentEditor() as? NSTextView)?.insertionPointColor = .white
        field.currentEditor()?.moveToEndOfDocument(nil)
    }

    @objc func showChat() { onShowChat() }

    /// Send is dim until there's something to send.
    private func updateSend() {
        sendButton.alphaValue = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.35 : 1
    }

    func controlTextDidChange(_ note: Notification) { updateSend() }

    @objc func toggleVoice() {
        if dictation.isRunning { return dictation.stop() }
        if !isComposing { compose() }
        setPlaceholder("Listening…")
        prefix = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        voiceButton.isLit = true
        dictation.start()
    }

    @objc func send() {
        dictation.stop()
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return NSSound.beep() }
        field.stringValue = ""
        draft = ""
        isComposing = false // so hide() doesn't keep the sent text as a draft
        hide()
        onSend(text)
    }

    // Return sends; Escape closes, keeping the draft.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): send(); return true
        case #selector(NSResponder.cancelOperation(_:)): hide(); return true
        default: return false
        }
    }
}

func screenFor(_ rect: NSRect) -> NSScreen {
    NSScreen.screens.first { $0.frame.intersects(rect) } ?? NSScreen.main ?? NSScreen.screens[0]
}

/// A borderless see-through panel that floats with Plip on every Space.
func configureFloating(_ panel: NSPanel) {
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    panel.hidesOnDeactivate = false
    panel.becomesKeyOnlyIfNeeded = false
    panel.appearance = NSAppearance(named: .darkAqua)
}

// MARK: - chatting with Claude

/// What Claude is told about where it's talking. It replaces Claude Code's
/// own system prompt, which is about coding.
let chatSystemPrompt = """
You are Claude, made by Anthropic, chatting with the user through Plip, a little \
water-droplet pet that floats on their Mac's desktop. Your replies appear in a small \
speech bubble beside Plip, so keep them short and conversational unless the user asks \
for more. Write plain text: no Markdown headings or tables.
"""
/// A reply that takes longer than this is given up on.
let chatTimeout: TimeInterval = 300

/// Chats with Claude in the background through the Claude Code command-line
/// tool (`claude -p`), signed in as you and with every tool turned off, so
/// it's just a conversation. Replies stream in as they're written.
final class ChatEngine {
    enum State { case idle, thinking, done, failed }
    private(set) var state = State.idle
    private(set) var message = ""
    private(set) var reply = ""
    private(set) var finishedAt = Date.distantPast
    /// The conversation a reply continues.
    private(set) var sessionID: String?
    var onChange: () -> Void = {}
    private var process: Process?
    private var buffer = Data()
    private var stderrTail = ""
    /// Bumped by every message, so output from one that was replaced is ignored.
    private var generation = 0

    var hasChat: Bool { state != .idle }

    func send(_ text: String, isReply: Bool) {
        process?.terminate() // a new message replaces one still being answered
        generation += 1
        let gen = generation
        message = text
        reply = ""
        buffer = Data()
        stderrTail = ""
        if !isReply { sessionID = nil }
        state = .thinking
        onChange()

        guard let claude = ChatEngine.claudePath() else {
            return fail("Couldn't find the claude command. Install Claude Code, then try again.", gen)
        }
        let dir = plipDir.appendingPathComponent("chat")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var argv = ["-p", text, "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                    "--tools", "", "--strict-mcp-config", "--disable-slash-commands",
                    "--system-prompt", chatSystemPrompt]
        if isReply, let id = sessionID { argv += ["--resume", id] }

        let p = Process()
        p.executableURL = claude
        p.arguments = argv
        p.currentDirectoryURL = dir
        p.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            DispatchQueue.main.async { self?.consume(data, gen) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let text = String(decoding: h.availableData, as: UTF8.self)
            DispatchQueue.main.async { self?.stderrTail = String(((self?.stderrTail ?? "") + text).suffix(600)) }
        }
        p.terminationHandler = { [weak self] _ in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            let rest = out.fileHandleForReading.readDataToEndOfFile()
            DispatchQueue.main.async {
                guard let self else { return }
                self.consume(rest, gen)
                self.consume(Data("\n".utf8), gen)
                guard gen == self.generation, self.state == .thinking else { return }
                if self.reply.isEmpty {
                    let why = self.stderrTail.split(separator: "\n").last { !$0.hasPrefix("Warning") }
                    self.fail(why.map(String.init) ?? "Claude didn't answer. Try again in a moment.", gen)
                } else {
                    self.finish(gen)
                }
            }
        }
        do { try p.run() } catch { return fail("Couldn't start Claude: \(error.localizedDescription)", gen) }
        process = p
        DispatchQueue.main.asyncAfter(deadline: .now() + chatTimeout) { [weak self] in
            guard let self, gen == self.generation, self.state == .thinking else { return }
            p.terminate()
            self.fail("Claude took too long to answer. Try again.", gen)
        }
    }

    /// Reads Claude's stream: one JSON event per line.
    private func consume(_ data: Data, _ gen: Int) {
        guard gen == generation, !data.isEmpty else { return }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(event, gen)
        }
    }

    private func handle(_ event: [String: Any], _ gen: Int) {
        switch event["type"] as? String {
        case "system":
            if event["subtype"] as? String == "init", let id = event["session_id"] as? String { sessionID = id }
        case "stream_event":
            guard let e = event["event"] as? [String: Any], e["type"] as? String == "content_block_delta",
                  let delta = e["delta"] as? [String: Any], let text = delta["text"] as? String else { return }
            reply += text
            onChange()
        case "result":
            if event["is_error"] as? Bool == true {
                fail((event["result"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Claude ran into a problem.", gen)
            } else {
                if let text = event["result"] as? String, !text.isEmpty { reply = text }
                finish(gen)
            }
        default: break
        }
    }

    private func finish(_ gen: Int) {
        guard gen == generation, state == .thinking else { return }
        state = .done
        finishedAt = Date()
        onChange()
    }

    private func fail(_ why: String, _ gen: Int) {
        guard gen == generation else { return }
        reply = why.trimmingCharacters(in: .whitespacesAndNewlines)
        state = .failed
        finishedAt = Date()
        onChange()
    }

    /// Where the claude command is. Plip starts at login with a bare PATH, so
    /// it looks in the usual places, then asks your login shell.
    static func claudePath() -> URL? {
        if let found = cachedPath { return found }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-lc", "command -v claude"]
        let out = Pipe()
        shell.standardOutput = out
        shell.standardError = FileHandle.nullDevice
        if (try? shell.run()) != nil {
            shell.waitUntilExit()
            let path = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if path.hasPrefix("/") { candidates.append(path) }
        }
        cachedPath = candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
        return cachedPath
    }
    private static var cachedPath: URL?
}

/// The bubble over Plip that follows a chat, as Codex's does: your message
/// and "Thinking…", then the start of Claude's answer with a tick. Hover for ×
/// (dismiss) and ↩ (a Follow up box in the bubble); click it to read the
/// whole answer.
let bubbleWidth: CGFloat = 300
let bubbleHeight: CGFloat = 52
/// Room around the pill for the × that sits on its corner.
let bubbleMargin: CGFloat = 9
let bubbleMaxTextHeight: CGFloat = 240
/// The Follow up box under the answer, and the space it takes.
let followUpHeight: CGFloat = 34
let followUpSpace: CGFloat = 44

/// The dark rounded well the Follow up box sits in. Clicking its padding
/// puts the cursor in the box rather than folding the bubble.
final class FieldWell: NSView {
    var onClick: () -> Void = {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick() }
    override func mouseUp(with event: NSEvent) {}
    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0, alpha: 0.5).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }
}

final class ChatBubble: NSObject, NSTextFieldDelegate {
    let panel = BarPanel(contentRect: NSRect(x: 0, y: 0, width: bubbleWidth, height: bubbleHeight),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let background = BarBackground()
    let icon = NSImageView()
    let title = NSTextField(labelWithString: "")
    let subtitle = NSTextField(labelWithString: "")
    let scroll = NSScrollView()
    let text = NSTextView()
    /// A dark × on a light circle, sitting on the bubble's corner.
    lazy var closeButton = BarButton(symbol: "xmark.circle.fill", label: "Dismiss", pointSize: 15,
                                     palette: [.black, NSColor(white: 0.92, alpha: 1)], target: self, action: #selector(dismiss))
    lazy var replyButton = BarButton(symbol: "return", label: "Follow up", pointSize: 13, target: self, action: #selector(reply))
    let well = FieldWell()
    let followUp = NSTextField()
    let chat: ChatEngine
    /// Plip's frame; the bubble sits over Plip, and over the ask bar when that's above Plip too.
    var anchor: () -> NSRect = { .zero }
    private(set) var isExpanded = false
    private var isHovered = false
    /// The Follow up box is open.
    private(set) var isReplying = false
    /// The app you were in, which gets the keyboard back when the box closes.
    private var previousApp: NSRunningApplication?

    init(chat: ChatEngine) {
        self.chat = chat
        super.init()
        configureFloating(panel)
        background.radius = 20
        background.fill = NSColor(srgbRed: 0.19, green: 0.19, blue: 0.2, alpha: 0.9)
        background.onEnter = { [weak self] in self?.setHovered(true) }
        background.onExit = { [weak self] in self?.setHovered(false) }
        background.onClick = { [weak self] in self?.toggleExpanded() }

        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .white
        title.lineBreakMode = .byTruncatingTail
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = NSColor(white: 1, alpha: 0.62)
        subtitle.wantsLayer = true
        for label in [title, subtitle] { label.maximumNumberOfLines = 1; label.cell?.truncatesLastVisibleLine = true }

        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.font = .systemFont(ofSize: 12.5)
        text.textColor = NSColor(white: 1, alpha: 0.88)
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        scroll.documentView = text
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder

        closeButton.showsHighlight = false
        replyButton.isRound = true

        followUp.isBordered = false
        followUp.drawsBackground = false
        followUp.focusRingType = .none
        followUp.font = .systemFont(ofSize: 13)
        followUp.textColor = .white
        followUp.cell?.isScrollable = true
        followUp.cell?.wraps = false
        followUp.delegate = self
        followUp.placeholderAttributedString = NSAttributedString(string: "Follow up", attributes: [
            .foregroundColor: NSColor(white: 1, alpha: 0.45), .font: NSFont.systemFont(ofSize: 13),
        ])
        well.addSubview(followUp)
        well.onClick = { [weak self] in
            guard let self else { return }
            self.panel.makeKey()
            self.panel.makeFirstResponder(self.followUp)
        }

        for v in [icon, title, subtitle, scroll, well, replyButton, closeButton] as [NSView] { background.addSubview(v) }
        panel.contentView = background
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            // Clicking elsewhere closes an empty Follow up box.
            guard let self, self.isReplying, self.followUp.stringValue.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            self.endReply()
        }
    }

    /// Redraws for the chat's latest state, and shows the bubble when there's
    /// something new to show.
    func update() {
        guard chat.hasChat else { return }
        title.stringValue = chat.message.replacingOccurrences(of: "\n", with: " ")
        let flat = chat.reply.split(whereSeparator: \.isNewline).joined(separator: " ")
        subtitle.layer?.removeAnimation(forKey: "pulse")
        switch chat.state {
        case .thinking where flat.isEmpty:
            subtitle.stringValue = "Thinking…"
            subtitle.lineBreakMode = .byTruncatingTail
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = 0.4
            pulse.duration = 0.8
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            subtitle.layer?.add(pulse, forKey: "pulse")
        case .thinking:
            subtitle.stringValue = flat
            subtitle.lineBreakMode = .byTruncatingHead // the newest words, as they arrive
        default:
            subtitle.stringValue = flat
            subtitle.lineBreakMode = .byTruncatingTail
        }
        let symbol: (String, NSColor)? = switch chat.state {
        case .done: ("checkmark.circle.fill", .systemGreen)
        case .failed: ("exclamationmark.circle.fill", .systemOrange)
        default: nil
        }
        icon.isHidden = symbol == nil
        if let (name, color) = symbol {
            icon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [.white, color])))
        }
        text.string = chat.reply
        layout()
        show()
    }

    private func layout() {
        let pill: NSRect
        // The Follow up box takes the bottom of the bubble; the rest sits above it.
        let footer = isReplying ? followUpSpace : 0
        if isExpanded {
            text.frame.size.width = bubbleWidth - 32
            text.layoutManager?.ensureLayout(for: text.textContainer!)
            let used = text.layoutManager?.usedRect(for: text.textContainer!).height ?? 16
            let textHeight = min(max(ceil(used), 16), bubbleMaxTextHeight)
            pill = NSRect(x: bubbleMargin, y: 0, width: bubbleWidth, height: 46 + textHeight + footer)
            scroll.frame = NSRect(x: pill.minX + 16, y: 12 + footer, width: bubbleWidth - 32, height: textHeight)
            text.frame = NSRect(x: 0, y: 0, width: scroll.frame.width, height: max(ceil(used), textHeight))
        } else {
            pill = NSRect(x: bubbleMargin, y: 0, width: bubbleWidth, height: bubbleHeight + footer)
        }
        well.isHidden = !isReplying
        well.frame = NSRect(x: pill.minX + 10, y: 10, width: bubbleWidth - 20, height: followUpHeight)
        followUp.frame = NSRect(x: 16, y: (followUpHeight - 18) / 2, width: well.frame.width - 32, height: 18)
        let size = NSSize(width: pill.maxX + 2, height: pill.maxY + bubbleMargin)
        background.frame = NSRect(origin: .zero, size: size)
        background.pill = pill
        scroll.isHidden = !isExpanded
        subtitle.isHidden = isExpanded
        let titleY = pill.maxY - 25
        let left = pill.minX + 16 + (icon.isHidden ? 0 : 20)
        let showsButtons = isHovered || isReplying
        let right = pill.maxX - (showsButtons ? 46 : 16)
        icon.frame = NSRect(x: pill.minX + 15, y: titleY, width: 16, height: 16)
        title.frame = NSRect(x: left, y: titleY - 1, width: right - left, height: 17)
        subtitle.frame = NSRect(x: pill.minX + 16, y: footer + 9, width: right - pill.minX - 16, height: 16)
        replyButton.frame = NSRect(x: pill.maxX - 42, y: isExpanded ? pill.maxY - 38 : footer + (bubbleHeight - 32) / 2,
                                   width: 32, height: 32)
        closeButton.frame = NSRect(x: pill.minX - 8, y: pill.maxY - 10, width: 18, height: 18)
        replyButton.isHidden = !showsButtons || chat.state == .thinking
        closeButton.isHidden = !showsButtons
        background.needsDisplay = true
        place()
    }

    /// Over Plip (and over the ask bar when that's above Plip), growing upwards,
    /// and kept on screen.
    func place() {
        let plip = anchor()
        let size = background.frame.size
        let visible = screenFor(plip).visibleFrame
        var y = AskBar.sitsAbove(plip) ? plip.maxY - 6 + barHeight + 4 : plip.maxY - 4
        if y + size.height > visible.maxY { y = max(visible.minY, plip.minY - size.height) }
        let x = min(max(plip.midX - size.width / 2, visible.minX + 4), visible.maxX - size.width - 4)
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        panel.invalidateShadow()
    }

    func show() {
        guard !panel.isVisible else { return }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; panel.animator().alphaValue = 1 }
    }

    @objc func dismiss() {
        if isReplying { endReply() }
        isExpanded = false
        setHovered(false)
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.12; panel.animator().alphaValue = 0 }) { [weak self] in
            self?.panel.orderOut(nil)
        }
    }

    /// ↩ opens the Follow up box, and closes it again.
    @objc func reply() {
        if isReplying { return endReply() }
        guard chat.state != .thinking else { return }
        isReplying = true
        layout()
        let front = NSWorkspace.shared.frontmostApplication
        if front != .current { previousApp = front }
        panel.makeKey()
        panel.makeFirstResponder(followUp)
        (followUp.currentEditor() as? NSTextView)?.insertionPointColor = .white
        followUp.currentEditor()?.moveToEndOfDocument(nil)
    }

    /// For `--follow-up` check runs: the box drawn open, without taking the keyboard.
    func previewFollowUp() {
        isReplying = true
        layout()
    }

    /// Closes the Follow up box (keeping what's typed) and hands the keyboard back.
    func endReply() {
        guard isReplying else { return }
        isReplying = false
        if NSApp.isActive, let app = previousApp, !app.isTerminated { app.activate() }
        previousApp = nil
        layout()
    }

    // Return sends the follow-up; Escape closes the box.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            let text = followUp.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { NSSound.beep(); return true }
            followUp.stringValue = ""
            endReply()
            isExpanded = false
            chat.send(text, isReply: true)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            endReply()
            return true
        default: return false
        }
    }

    func toggleExpanded() {
        isExpanded.toggle()
        layout()
    }

    /// The ^ on the ask bar: brings the bubble back, or opens it up.
    func reveal() {
        guard chat.hasChat else { return }
        if panel.isVisible { return toggleExpanded() }
        update()
    }

    func setHovered(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        if panel.isVisible { layout() }
    }
}

final class Overlay: NSObject, NSApplicationDelegate, WKNavigationDelegate {
    var plipWidth: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: "width")
        guard saved > 0 else { return defaultWidth }
        // A size saved by an older version (Large was 150) moves to the
        // nearest size offered now, so the menu still ticks it.
        let nearest = sizes.map(\.width).min { abs($0 - saved) < abs($1 - saved) } ?? defaultWidth
        if nearest != saved { UserDefaults.standard.set(Double(nearest), forKey: "width") }
        return nearest
    }()
    var panelSize: NSSize { panelFrameSize(for: plipWidth) }

    lazy var panel = NSPanel(contentRect: NSRect(origin: .zero, size: panelSize),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    lazy var web = WKWebView(frame: NSRect(origin: .zero, size: panelSize))
    lazy var handle = Handle(frame: NSRect(origin: .zero, size: panelSize))
    let askBar = AskBar()
    let chat = ChatEngine()
    lazy var bubble = ChatBubble(chat: chat)
    var isAskBarOn: Bool {
        get { UserDefaults.standard.object(forKey: "askBar") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "askBar") }
    }
    var isReady = false
    var drawnMood: String?
    var lovedUntil = Date.distantPast
    var nextHoverPetAt = Date().addingTimeInterval(launchGrace)
    var isMusicPlaying = false
    var dance = 0
    var nextDanceAt = Date.distantPast
    var isVibeOn: Bool {
        get { UserDefaults.standard.object(forKey: "vibe") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "vibe") }
    }
    var timer: Timer?

    func applicationDidFinishLaunching(_ note: Notification) {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isMovable = false

        web.setValue(false, forKey: "drawsBackground")
        web.navigationDelegate = self
        web.loadHTMLString(page, baseURL: nil)

        handle.onClick = { [weak self] in self?.openClaude() }
        handle.onPet = { [weak self] in self?.pet() }
        handle.onMoved = { [weak self] in
            self?.savePosition()
            self?.bubble.place()
        }
        handle.onHover = { [weak self] isOver in
            guard let self else { return }
            if isOver {
                self.hoverPet()
                if self.isAskBarOn { self.askBar.show() }
            }
            self.tick()
        }
        // Dragging or clicking Plip puts the bar away; the next hover brings it back.
        handle.onPress = { [weak self] in self?.askBar.hide() }
        askBar.anchor = { [weak self] in self?.panel.frame ?? .zero }
        askBar.onSend = { [weak self] text in self?.chat.send(text, isReply: false) }
        askBar.hasChat = { [weak self] in self?.chat.hasChat ?? false }
        askBar.onShowChat = { [weak self] in self?.bubble.reveal() }
        bubble.anchor = { [weak self] in self?.panel.frame ?? .zero }
        chat.onChange = { [weak self] in
            self?.bubble.update()
            self?.tick()
            // Happy (or sad) for a moment once the answer is in, then back to normal.
            DispatchQueue.main.asyncAfter(deadline: .now() + chatReactionFor + 0.1) { self?.tick() }
        }
        handle.onDragged = { [weak self] in self?.bubble.place() }
        handle.makeMenu = { [weak self] in self?.menu() ?? NSMenu() }

        let root = NSView(frame: NSRect(origin: .zero, size: panelSize))
        web.autoresizingMask = [.width, .height]
        handle.autoresizingMask = [.width, .height]
        root.addSubview(web)
        root.addSubview(handle)
        panel.contentView = root
        panel.setFrameOrigin(restoredPosition())
        panel.orderFrontRegardless()

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if !self.isOnScreen(self.panel.frame.origin) { self.panel.setFrameOrigin(self.defaultPosition()) }
        }

        listenForMusic()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isReady = true
        web.evaluateJavaScript("size(\(Int(plipWidth)))")
        tick()
        // For checking the art: `--vibe` dances, `--dance <n>` holds one dance.
        if let i = args.firstIndex(of: "--dance"), args.indices.contains(i + 1), let n = Int(args[i + 1]) {
            dance = n
            nextDanceAt = .distantFuture
        }
        if args.contains("--vibe") { isMusicPlaying = true; tick() }
        if let out = snapshotPath { snapshot(to: out) }
        if let out = barSnapshotPath { barSnapshot(to: out) }
        if let message = chatCheckMessage { chatCheck(message) }
        if args.contains("--open-claude") {  // what a click does, for checking it
            openClaude()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
        }
    }

    /// `--snapshot <file.png>`: draws Plip once, saves it and quits (for checking the art).
    func snapshot(to path: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            self.web.takeSnapshot(with: nil) { image, _ in
                if let tiff = image?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                }
                exit(0)
            }
        }
    }

    /// `--bar-snapshot <file.png>` (with `--compose` for the text field): draws
    /// the ask bar once, saves it, says whether it took the keyboard, and quits.
    func barSnapshot(to path: String) {
        askBar.show()
        if args.contains("--rehover") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.askBar.hide() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { self.askBar.show() }
        }
        if args.contains("--compose") {
            askBar.compose()
            if let i = args.firstIndex(of: "--text"), args.indices.contains(i + 1) { askBar.field.stringValue = args[i + 1] }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
            print("bar visible \(self.askBar.panel.isVisible), alpha \(self.askBar.panel.alphaValue)")
            let view = self.askBar.background
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            let editing = self.askBar.panel.firstResponder === self.askBar.field.currentEditor()
            print("bar frame \(self.askBar.panel.frame), plip frame \(self.panel.frame)")
            print("key \(self.askBar.panel.isKeyWindow), editing \(editing), app active \(NSApp.isActive)")
            exit(0)
        }
    }

    /// `--chat <message>` (with `--reply <message>` to go on, `--expand` to open
    /// the bubble, and `--bubble-snapshot <file.png>`): a real chat with Claude,
    /// printing each answer and saving the bubble at the end.
    func chatCheck(_ message: String) {
        var replies = args.firstIndex(of: "--reply").flatMap { args.indices.contains($0 + 1) ? [args[$0 + 1]] : nil } ?? []
        let previous = chat.onChange
        chat.onChange = { [weak self] in
            previous()
            guard let self, self.chat.state == .done || self.chat.state == .failed else { return }
            print("\(self.chat.state) session \(self.chat.sessionID ?? "none"), mood \(self.drawnMood ?? "?")")
            print("  you: \(self.chat.message)\n  claude: \(self.chat.reply)")
            if !replies.isEmpty { return self.chat.send(replies.removeFirst(), isReply: true) }
            if args.contains("--expand") { self.bubble.toggleExpanded() }
            if args.contains("--hover") { self.bubble.setHovered(true) }
            if args.contains("--follow-up") { self.bubble.previewFollowUp() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                if let i = args.firstIndex(of: "--bubble-snapshot"), args.indices.contains(i + 1) {
                    let view = self.bubble.background
                    if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                        view.cacheDisplay(in: view.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
                    }
                }
                print("bubble frame \(self.bubble.panel.frame), plip frame \(self.panel.frame)")
                exit(0)
            }
        }
        chat.send(message, isReply: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { print("while thinking, mood \(self.drawnMood ?? "?")") }
    }

    // MARK: state

    func tick() {
        guard isReady else { return }
        let now = Date()
        // Asked of the pointer itself, so a missed exit (say, behind a menu)
        // can't leave Plip stuck with heart eyes.
        let isHovered = NSMouseInRect(NSEvent.mouseLocation, panel.frame, false)
        let fromClaude = combine(readSessions(now: now))
        // Hearts beat everything; then a fresh happy or sad from Claude; then
        // the disco while Apple Music plays; then whatever Claude is doing.
        let isDancing = isMusicPlaying && isVibeOn && !["happy", "sad"].contains(fromClaude)
        let mood = isHovered || now < lovedUntil ? "loved" : chatMood(now: now) ?? (isDancing ? "vibing" : fromClaude)
        let art = mood == "vibing" ? currentDance(now: now) : mood
        guard art != drawnMood else { return }
        drawnMood = art
        web.evaluateJavaScript("draw(\(jsString(sprite(art) ?? sprite(mood) ?? "")))")
    }

    /// Plip works while Claude thinks over a chat, then cheers (or frowns)
    /// for a moment when the answer comes.
    func chatMood(now: Date) -> String? {
        switch chat.state {
        case .thinking: return "working"
        case .done where now.timeIntervalSince(chat.finishedAt) < chatReactionFor: return "happy"
        case .failed where now.timeIntervalSince(chat.finishedAt) < chatReactionFor: return "sad"
        default: return nil
        }
    }

    /// The dance to show now, switching to a different one, at random, every
    /// 10 to 15 seconds. The plugin draws them as vibing-0.svg, vibing-1.svg, …
    func currentDance(now: Date) -> String {
        if now >= nextDanceAt {
            let count = danceCount()
            if count > 1 {
                let next = Int.random(in: 0..<(count - 1))
                dance = next >= dance ? next + 1 : next // never the same one twice running
            }
            nextDanceAt = now.addingTimeInterval(.random(in: danceEvery))
        }
        return "vibing-\(dance)"
    }

    func danceCount() -> Int {
        var n = 0
        while FileManager.default.fileExists(atPath: spritesDir.appendingPathComponent("vibing-\(n).svg").path) { n += 1 }
        return n
    }

    /// Plip dances while Apple Music plays. Music says so on every play, pause
    /// and stop; quitting it stops the music too. Music already playing when
    /// Plip starts is picked up at its next play, pause or track change.
    func listenForMusic() {
        for name in musicNotifications {
            DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name(name), object: nil, queue: .main
            ) { [weak self] note in
                self?.isMusicPlaying = (note.userInfo?["Player State"] as? String) == "Playing"
                self?.tick()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == musicBundleID else { return }
            self?.isMusicPlaying = false
            self?.tick()
        }
    }

    /// The pointer arriving over Plip is a pet, once per visit.
    func hoverPet() {
        guard Date() >= nextHoverPetAt else { return }
        nextHoverPetAt = Date().addingTimeInterval(hoverPetCooldown)
        pet()
    }

    func pet() {
        let fm = FileManager.default
        try? fm.createDirectory(at: inboxDir, withIntermediateDirectories: true)
        let file = inboxDir.appendingPathComponent("pet-\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString)")
        fm.createFile(atPath: file.path, contents: Data())
        tick()
    }

    /// Brings the Claude desktop app to the front: launches it when it's closed,
    /// and reopens its window when it's running with none open.
    func openClaude() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeBundleID) else {
            NSSound.beep()
            return
        }
        // Plip's panel never takes focus, so take it for this click and hand
        // it straight to Claude; otherwise macOS may open Claude behind.
        if #available(macOS 14.0, *) {
            NSApp.activate()
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: claudeBundleID)
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            guard error != nil else { return }
            DispatchQueue.main.async { NSSound.beep() }
        }
    }

    // MARK: position

    func defaultPosition() -> NSPoint {
        let f = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        return NSPoint(x: f.maxX - panelSize.width - 24, y: f.minY + 24)
    }

    func isOnScreen(_ p: NSPoint) -> Bool {
        let r = NSRect(origin: p, size: panelSize).insetBy(dx: 40, dy: 40)
        return NSScreen.screens.contains { $0.frame.intersects(r) }
    }

    func restoredPosition() -> NSPoint {
        let d = UserDefaults.standard
        guard d.object(forKey: "x") != nil else { return defaultPosition() }
        let p = NSPoint(x: d.double(forKey: "x"), y: d.double(forKey: "y"))
        return isOnScreen(p) ? p : defaultPosition()
    }

    func savePosition() {
        UserDefaults.standard.set(panel.frame.origin.x, forKey: "x")
        UserDefaults.standard.set(panel.frame.origin.y, forKey: "y")
    }

    // MARK: menu

    func menu() -> NSMenu {
        let m = NSMenu()
        m.addItem(withTitle: "Open Claude", action: #selector(openFromMenu), keyEquivalent: "").target = self
        m.addItem(withTitle: "Ask Claude…", action: #selector(askFromMenu), keyEquivalent: "").target = self
        m.addItem(withTitle: "Pet Plip ♥  (or Option-click)", action: #selector(petFromMenu), keyEquivalent: "").target = self
        let sizeItem = NSMenuItem(title: "Size", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        for (i, size) in sizes.enumerated() {
            let item = sizeMenu.addItem(withTitle: size.name, action: #selector(setSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = size.width == plipWidth ? .on : .off
        }
        sizeItem.submenu = sizeMenu
        m.addItem(sizeItem)
        let vibe = m.addItem(withTitle: "Dance to Apple Music", action: #selector(toggleVibe), keyEquivalent: "")
        vibe.target = self
        vibe.state = isVibeOn ? .on : .off
        let bar = m.addItem(withTitle: "Show Ask Bar on Hover", action: #selector(toggleAskBar), keyEquivalent: "")
        bar.target = self
        bar.state = isAskBarOn ? .on : .off
        m.addItem(withTitle: "Move Plip Back to the Corner", action: #selector(resetPosition), keyEquivalent: "").target = self
        m.addItem(.separator())
        m.addItem(withTitle: "Hide Until Next Login", action: #selector(quit), keyEquivalent: "").target = self
        m.addItem(withTitle: "Turn Off Overlay", action: #selector(turnOff), keyEquivalent: "").target = self
        return m
    }

    @objc func petFromMenu() {
        lovedUntil = Date().addingTimeInterval(lovedFor)
        pet()
    }
    @objc func openFromMenu() { openClaude() }
    @objc func askFromMenu() { askBar.compose() }
    @objc func toggleAskBar() {
        isAskBarOn.toggle()
        if !isAskBarOn { askBar.hide() }
    }
    @objc func toggleVibe() {
        isVibeOn.toggle()
        tick()
    }

    /// Grows or shrinks Plip around the bottom-right corner, so it stays put.
    @objc func setSize(_ item: NSMenuItem) {
        askBar.hide()
        defer { bubble.place() }
        plipWidth = sizes[item.tag].width
        UserDefaults.standard.set(Double(plipWidth), forKey: "width")
        let old = panel.frame
        let new = panelSize
        panel.setFrame(NSRect(x: old.maxX - new.width, y: old.minY, width: new.width, height: new.height), display: true)
        web.evaluateJavaScript("size(\(Int(plipWidth)))")
        if UserDefaults.standard.object(forKey: "x") != nil { savePosition() }
    }

    @objc func resetPosition() {
        askBar.hide()
        panel.setFrameOrigin(defaultPosition())
        bubble.place()
        UserDefaults.standard.removeObject(forKey: "x")
        UserDefaults.standard.removeObject(forKey: "y")
    }

    // A clean exit: launchd leaves Plip closed until the next login.
    @objc func quit() { NSApp.terminate(nil) }

    /// Off for good: no start at login, and the plugin puts Plip back in the
    /// Claude app's corner. `/plip overlay on`, or opening Plip Overlay
    /// yourself, turns it back on.
    @objc func turnOff() {
        FileManager.default.createFile(atPath: disabledMarker.path, contents: Data())
        launchctl("disable", "gui/\(getuid())/\(serviceLabel)")
        NSApp.terminate(nil)
    }
}

let serviceLabel = "com.omprabhu31.plip-overlay"
let disabledMarker = plipDir.appendingPathComponent("overlay-disabled")

@discardableResult
func launchctl(_ args: String...) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

let args = CommandLine.arguments
let snapshotPath = args.firstIndex(of: "--snapshot").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }

let barSnapshotPath = args.firstIndex(of: "--bar-snapshot").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }

let chatCheckMessage = args.firstIndex(of: "--chat").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }

let isCheckRun = snapshotPath != nil || barSnapshotPath != nil || chatCheckMessage != nil || args.contains("--open-claude")

// One Plip at a time.
let me = Bundle.main.bundleIdentifier ?? serviceLabel
if !isCheckRun, NSRunningApplication.runningApplications(withBundleIdentifier: me).contains(where: { $0 != .current }) {
    exit(0)
}

// Opening Plip Overlay yourself (not launchd at login) turns it back on.
let isFromLogin = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == serviceLabel
if !isCheckRun, !isFromLogin, FileManager.default.fileExists(atPath: disabledMarker.path) {
    try? FileManager.default.removeItem(at: disabledMarker)
    launchctl("enable", "gui/\(getuid())/\(serviceLabel)")
}

let app = NSApplication.shared
let overlay = Overlay()
app.delegate = overlay
app.setActivationPolicy(.accessory)
app.run()
