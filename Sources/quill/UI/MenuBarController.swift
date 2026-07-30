import AppKit

/// Status bar item in the top-right of the menu bar. Shows recording state at
/// a glance and provides the only persistent control surface for the daemon
/// (since we run as `.accessory` — no dock icon, no main window).
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu: NSMenu
    private let stateLabel: NSMenuItem
    private let transcriptionLabel: NSMenuItem
    private let toggleItem: NSMenuItem
    private let recentHeader: NSMenuItem
    private let recentEnd: NSMenuItem

    var onToggle: (() -> Void)?
    var onOpenFolder: (() -> Void)?
    var onQuit: (() -> Void)?

    /// Supplies recent session folders, newest first. Called every time the
    /// menu opens, so a meeting that finished a moment ago is already there.
    var recentSessions: (() -> [URL])?
    var onOpenSession: ((URL) -> Void)?

    /// Capture-target picker. The candidate list is refreshed in the background
    /// each time the menu opens, so it reflects what's actually on screen.
    var onPickTarget: ((CaptureTarget) -> Void)?
    private let captureItem: NSMenuItem
    private let captureMenu = NSMenu()
    private var candidates: [CaptureCandidate] = []

    /// How many past meetings to list. Long enough to cover "the one from this
    /// morning", short enough that the menu stays a menu.
    private static let recentLimit = 8

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        menu = NSMenu()
        menu.autoenablesItems = false

        stateLabel = NSMenuItem(title: "idle", action: nil, keyEquivalent: "")
        stateLabel.isEnabled = false

        transcriptionLabel = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        transcriptionLabel.isEnabled = false
        transcriptionLabel.isHidden = true

        toggleItem = NSMenuItem(
            title: "Start recording",
            action: #selector(toggleClicked),
            keyEquivalent: "r"
        )

        captureItem = NSMenuItem(title: "Record", action: nil, keyEquivalent: "")

        recentHeader = NSMenuItem(title: "Recent meetings", action: nil, keyEquivalent: "")
        recentHeader.isEnabled = false
        // Marks the end of the dynamic run; everything between the header and
        // this separator is rebuilt each time the menu opens.
        recentEnd = NSMenuItem.separator()

        super.init()

        let openFolder = NSMenuItem(
            title: "Open recordings folder",
            action: #selector(openFolderClicked),
            keyEquivalent: "o"
        )
        let quit = NSMenuItem(
            title: "Quit quill",
            action: #selector(quitClicked),
            keyEquivalent: "q"
        )

        menu.addItem(stateLabel)
        menu.addItem(transcriptionLabel)
        menu.addItem(.separator())
        menu.addItem(toggleItem)
        captureItem.submenu = captureMenu
        menu.addItem(captureItem)
        menu.addItem(openFolder)
        menu.addItem(.separator())
        menu.addItem(recentHeader)
        menu.addItem(recentEnd)
        menu.addItem(quit)

        for item in [toggleItem, openFolder, quit] {
            item.target = self
        }

        menu.delegate = self
        statusItem.menu = menu

        if let button = statusItem.button {
            let image = Self.featherImage()
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeft
        }
    }

    /// Reflect recording state in the icon tint and menu item titles. The
    /// menu bar shows only the feather (red while recording); the elapsed
    /// counter lives in the menu's state label. Call once a second while
    /// recording.
    func update(recording: Bool, elapsed: String?) {
        stateLabel.title = recording ? "● recording · \(elapsed ?? "0:00")" : "idle"
        toggleItem.title = recording ? "Stop recording" : "Start recording"
        statusItem.button?.contentTintColor = recording ? .systemRed : nil
    }

    /// Show transcription progress/failure as a second status line in the
    /// menu; nil hides it. Independent of recording state — a new recording
    /// can run while the last one transcribes.
    func updateTranscription(_ text: String?) {
        transcriptionLabel.title = text ?? ""
        transcriptionLabel.isHidden = text == nil
    }

    // MARK: - Recent meetings

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        rebuildRecents()
        rebuildCaptureMenu()
        // Enumerating windows is an async ScreenCaptureKit call, so it can't
        // finish inside this callback — refresh the cache for the next open.
        CaptureSources.candidates { list in
            Task { @MainActor [weak self] in
                guard let self, self.candidates != list else { return }
                self.candidates = list
                self.rebuildCaptureMenu()
            }
        }
    }

    /// "Record ▸ Entire screen / <app>". The current choice is checked, and the
    /// parent item shows it inline so you can see what you're about to capture
    /// without opening the submenu.
    private func rebuildCaptureMenu() {
        let current = CaptureTarget.load()
        captureItem.title = "Record: \(current.label)"
        captureMenu.removeAllItems()

        let whole = NSMenuItem(title: "Entire screen", action: #selector(pickTarget(_:)), keyEquivalent: "")
        whole.target = self
        whole.state = current == .display ? .on : .off
        captureMenu.addItem(whole)

        // A saved app that isn't running right now would otherwise vanish from
        // the menu, leaving no way to see or change what's selected.
        var list = candidates
        if case .application(let bundleID, let name) = current,
           !list.contains(where: { $0.bundleID == bundleID }) {
            list.insert(CaptureCandidate(bundleID: bundleID, name: name), at: 0)
        }
        guard !list.isEmpty else { return }
        captureMenu.addItem(.separator())

        for candidate in list {
            let item = NSMenuItem(
                title: candidate.name,
                action: #selector(pickTarget(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = candidate
            item.state = current == .application(bundleID: candidate.bundleID, name: candidate.name)
                ? .on : .off
            captureMenu.addItem(item)
        }
    }

    @objc private func pickTarget(_ sender: NSMenuItem) {
        let target: CaptureTarget
        if let candidate = sender.representedObject as? CaptureCandidate {
            target = .application(bundleID: candidate.bundleID, name: candidate.name)
        } else {
            target = .display
        }
        CaptureTarget.save(target)
        rebuildCaptureMenu()
        onPickTarget?(target)
    }

    private func rebuildRecents() {
        let start = menu.index(of: recentHeader) + 1
        while menu.index(of: recentEnd) > start {
            menu.removeItem(at: start)
        }

        let sessions = Array((recentSessions?() ?? []).prefix(Self.recentLimit))
        guard !sessions.isEmpty else {
            let empty = NSMenuItem(title: "  no meetings yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.insertItem(empty, at: start)
            return
        }

        for (offset, dir) in sessions.enumerated() {
            let item = NSMenuItem(
                title: Self.label(for: dir),
                action: #selector(recentClicked(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = dir
            menu.insertItem(item, at: start + offset)
        }
    }

    /// Session folders are named yyyy.MM.dd-HHmm. Render that as something a
    /// human recognizes; fall back to the raw name if it doesn't parse.
    private static func label(for dir: URL) -> String {
        let name = dir.lastPathComponent
        let when = folderParser.date(from: name).map { displayFormat.string(from: $0) } ?? name
        guard let title = title(in: dir), title != "Miscellaneous" else { return when }
        return "\(title) — \(when)"
    }

    private static func title(in dir: URL) -> String? {
        guard
            let data = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json["title"] as? String
    }

    private static let folderParser: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy.MM.dd-HHmm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let displayFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE MMM d, h:mm a"
        return f
    }()

    // Inlined Lucide feather SVG. Keeping it in source means the executable
    // has no separate resource bundle to install alongside it — true
    // single-binary.
    private static let featherSVG = """
    <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" \
    viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" \
    stroke-linecap="round" stroke-linejoin="round">\
    <path d="M12.67 19a2 2 0 0 0 1.416-.588l6.154-6.172a6 6 0 0 0-8.49-8.49L5.586 9.914A2 2 0 0 0 5 11.328V18a1 1 0 0 0 1 1z"/>\
    <path d="M16 8 2 22"/>\
    <path d="M17.5 15H9"/>\
    </svg>
    """

    private static func featherImage() -> NSImage? {
        guard let data = featherSVG.data(using: .utf8),
              let image = NSImage(data: data)
        else { return nil }
        // Menu-bar status icons are nominally 18pt tall; size the SVG to match.
        image.size = NSSize(width: 16, height: 16)
        return image
    }

    @objc private func toggleClicked() { onToggle?() }
    @objc private func openFolderClicked() { onOpenFolder?() }
    @objc private func quitClicked() { onQuit?() }

    @objc private func recentClicked(_ sender: NSMenuItem) {
        guard let dir = sender.representedObject as? URL else { return }
        onOpenSession?(dir)
    }
}
