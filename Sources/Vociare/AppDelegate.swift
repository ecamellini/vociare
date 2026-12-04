import AVFoundation
import AppKit
import OSLog
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let logger = Logger(subsystem: "me.ecamel.vociare", category: "App")
    private let transcriber = Transcriber(idleTimeout: .seconds(10 * 60))
    private let recorder = Recorder()
    private let overlay = Overlay()
    private let startSound = Chime.start
    private let stopSound = Chime.stop
    private lazy var hotkey = HotkeyMonitor(
        holdThreshold: 0.25,
        onStart: { [weak self] in self?.startDictation() },
        onStop: { [weak self] in self?.stopDictation() },
        onCancel: { [weak self] in self?.cancelDictation() }
    )
    private var statusItem: NSStatusItem?
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let keyItem = NSMenuItem(title: "Dictation Key", action: nil, keyEquivalent: "")
    private static let dictationKeyKey = "dictationKey"
    private lazy var loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
    private lazy var noiseItem = NSMenuItem(title: "Reduce Background Noise", action: #selector(toggleVoiceProcessing), keyEquivalent: "")
    private static let voiceProcessingKey = "voiceProcessing"
    private lazy var latinItem = NSMenuItem(title: "Latin Alphabet Only", action: #selector(toggleLatinScriptOnly), keyEquivalent: "")
    static let latinScriptOnlyKey = "latinScriptOnly"
    private lazy var replacementsItem = NSMenuItem(title: "Edit Replacements…", action: #selector(editReplacements), keyEquivalent: "")
    private let pasteLastItem = NSMenuItem(title: "Paste Last Dictation", action: nil, keyEquivalent: "")
    private let recentItem = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
    private var isRecording = false
    private var microphoneFailed = false
    private var pendingTranscriptions = 0
    // In memory only, so dictated text never lands on disk.
    private var history: [String] = []
    private static let historyLimit = 10

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = VociareIcon.menuBarImage(recording: false)
        let menu = NSMenu()
        menu.delegate = self
        // Otherwise NSMenu enables every item with a target, and menuNeedsUpdate's isEnabled does nothing.
        menu.autoenablesItems = false
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        pasteLastItem.target = self
        pasteLastItem.action = #selector(pasteFromHistory(_:))
        menu.addItem(pasteLastItem)
        recentItem.submenu = NSMenu()
        menu.addItem(recentItem)
        menu.addItem(.separator())
        keyItem.submenu = NSMenu()
        keyItem.submenu?.items = DictationKey.allCases.map { key in
            let item = NSMenuItem(title: key.menuTitle, action: #selector(selectDictationKey(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key.rawValue
            return item
        }
        menu.addItem(keyItem)
        noiseItem.target = self
        menu.addItem(noiseItem)
        latinItem.target = self
        latinItem.toolTip = "Drop Cyrillic and Greek letters, which the model sometimes writes for Latin-script languages"
        menu.addItem(latinItem)
        replacementsItem.target = self
        replacementsItem.toolTip = "Rules that fix words the model gets wrong, such as cloud code -> Claude Code"
        menu.addItem(replacementsItem)
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(NSMenuItem(title: "Quit Vociare", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item

        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        recorder.voiceProcessing = UserDefaults.standard.bool(forKey: Self.voiceProcessingKey)
        hotkey.key = UserDefaults.standard.string(forKey: Self.dictationKeyKey).flatMap { DictationKey(rawValue: $0) } ?? .rightCommand
        hotkey.start()
    }

    /// Opening Vociare again (Spotlight, Finder) shows its menu under the pointer: with a crowded menu bar the
    /// notch can hide the icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let menu = statusItem?.menu else { return false }
        NSApp.activate()
        // After returning, so the reopen event isn't held up by the menu's tracking loop.
        DispatchQueue.main.async { menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) }
        return false
    }

    /// A status item's menu never takes focus, a reopened one did: closing it gives focus back to the app
    /// underneath, where Paste Last Dictation, Recent and the next dictation paste.
    func menuDidClose(_ menu: NSMenu) {
        if NSApp.isActive { NSApp.hide(nil) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        statusLine.title =
            !hotkey.isRunning ? "Needs Accessibility permission"
            : AVCaptureDevice.authorizationStatus(for: .audio) != .authorized ? "Needs Microphone permission"
            : !Recorder.hasInputDevice ? "No microphone connected"
            : microphoneFailed ? "The microphone didn't start: check Sound → Input"
            : "Hold \(hotkey.key.name) to dictate · " + modelStatus
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        noiseItem.state = UserDefaults.standard.bool(forKey: Self.voiceProcessingKey) ? .on : .off
        latinItem.state = UserDefaults.standard.bool(forKey: Self.latinScriptOnlyKey) ? .on : .off
        for item in keyItem.submenu?.items ?? [] {
            item.state = item.representedObject as? String == hotkey.key.rawValue ? .on : .off
        }
        pasteLastItem.representedObject = history.first
        pasteLastItem.isEnabled = !history.isEmpty
        recentItem.isEnabled = !history.isEmpty
        recentItem.submenu?.items = history.map { text in
            let item = NSMenuItem(title: Self.menuTitle(text), action: #selector(pasteFromHistory(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = text
            item.toolTip = text
            return item
        }
    }

    /// Pastes into whichever field has focus: the app underneath the menu (`menuDidClose`).
    @objc private func pasteFromHistory(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        // Cmd+V posted while the menu is still closing can reach the menu instead of the app.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { Paster.paste(text) }
    }

    private static func menuTitle(_ text: String) -> String {
        let line = text.replacingOccurrences(of: "\n", with: " ")
        return line.count > 60 ? line.prefix(60) + "…" : line
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            let service = SMAppService.mainApp
            try service.status == .enabled ? service.unregister() : service.register()
        } catch {
            logger.error("Launch at login change failed: \(error)")
        }
    }

    @objc private func selectDictationKey(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let key = DictationKey(rawValue: raw) else { return }
        hotkey.key = key
        UserDefaults.standard.set(raw, forKey: Self.dictationKeyKey)
    }

    @objc private func toggleVoiceProcessing() {
        recorder.voiceProcessing.toggle()
        UserDefaults.standard.set(recorder.voiceProcessing, forKey: Self.voiceProcessingKey)
    }

    @objc private func toggleLatinScriptOnly() {
        let defaults = UserDefaults.standard
        defaults.set(!defaults.bool(forKey: Self.latinScriptOnlyKey), forKey: Self.latinScriptOnlyKey)
    }

    @objc private func editReplacements() {
        let url = Replacements.url
        if !FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(Replacements.template.utf8).write(to: url)
            } catch {
                logger.error("Creating the replacements file failed: \(error, privacy: .public)")
                return
            }
        }
        NSWorkspace.shared.open(url)
    }

    private var modelStatus: String {
        switch transcriber.modelState {
        case .unloaded: "model unloaded"
        case .loading: "model loading…"
        case .ready: "model in memory"
        }
    }

    private func startDictation() {
        let pressed = ContinuousClock.now
        do {
            try recorder.start(
                // A microphone can take a while to deliver audio (voice processing, Bluetooth headphones on a Mac
                // without its own): the chime waits for the first audio, so words spoken right after it aren't lost.
                onReady: { [weak self] in
                    guard let self, self.isRecording else { return }
                    self.startSound?.play()
                    self.logger.notice("Listening after \(ContinuousClock.now - pressed, privacy: .public)")
                },
                onLevel: { [weak self] level in self?.overlay.push(level: level) }
            )
        } catch {
            logger.error("Microphone failed to start: \(error, privacy: .public)")
            // A missing device has its own status line, which clears as soon as one is connected.
            microphoneFailed = (error as? RecorderError) != .noInputDevice
            // Otherwise holding the key does nothing at all; the menu's first line says why.
            NSSound.beep()
            return
        }
        microphoneFailed = false
        transcriber.warmUp()
        isRecording = true
        statusItem?.button?.image = VociareIcon.menuBarImage(recording: true)
        overlay.show()
        logger.notice("Dictation started")
    }

    /// Esc while holding the key: the audio is dropped, nothing transcribed or pasted.
    private func cancelDictation() {
        guard isRecording else { return }
        isRecording = false
        statusItem?.button?.image = VociareIcon.menuBarImage(recording: false)
        recorder.cancel()
        transcriber.coolDown()
        // An earlier dictation may still be transcribing, and gets the overlay back.
        if pendingTranscriptions == 0 { overlay.hide() } else { overlay.showTranscribing() }
        logger.notice("Dictation cancelled")
    }

    private func stopDictation() {
        guard isRecording else { return }
        isRecording = false
        statusItem?.button?.image = VociareIcon.menuBarImage(recording: false)
        stopSound?.play()
        overlay.showTranscribing()
        pendingTranscriptions += 1
        let targetApp = NSWorkspace.shared.frontmostApplication
        Task {
            defer {
                pendingTranscriptions -= 1
                // A newer dictation may still be recording or transcribing, and owns the overlay.
                if pendingTranscriptions == 0 && !isRecording { overlay.hide() }
            }
            do {
                let text = Replacements.apply(to: try await transcriber.transcribe(
                    try recorder.stop(), latinScriptOnly: UserDefaults.standard.bool(forKey: Self.latinScriptOnlyKey)))
                logger.notice("Transcribed \(text.count) characters")
                guard !text.isEmpty else { return }
                history = Array(([text] + history).prefix(Self.historyLimit))
                // A slow first load can finish after the user moved on; the text stays in Recent instead.
                guard NSWorkspace.shared.frontmostApplication == targetApp else {
                    logger.notice("Focus moved during transcription; kept in Recent instead of pasting")
                    return
                }
                Paster.paste(text)
            } catch {
                logger.error("Transcription failed: \(error, privacy: .public)")
            }
        }
    }
}
