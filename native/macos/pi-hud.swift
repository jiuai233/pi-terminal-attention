import AppKit
import Darwin
import Foundation

struct Config {
    var kind: String = "done"
    var title: String = "Work"
    var subtitle: String = ""
    var body: String = "已完成当前轮次"
    var statusText: String = ""
    var iconPath: String = ""
    var tty: String = ""
    var duration: Double = 5.0
    var slot: Int? = nil
    var position: String = "top-right"
}

func parseArgs() -> Config {
    var cfg = Config()
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        let key = args[i]
        let next: String? = (i + 1 < args.count) ? args[i + 1] : nil
        switch key {
        case "--kind": if let v = next { cfg.kind = v; i += 1 }
        case "--title": if let v = next { cfg.title = v; i += 1 }
        case "--subtitle": if let v = next { cfg.subtitle = v; i += 1 }
        case "--body": if let v = next { cfg.body = v; i += 1 }
        case "--status": if let v = next { cfg.statusText = v; i += 1 }
        case "--icon": if let v = next { cfg.iconPath = v; i += 1 }
        case "--tty": if let v = next { cfg.tty = v; i += 1 }
        case "--duration": if let v = next, let d = Double(v) { cfg.duration = max(1.5, d); i += 1 }
        case "--slot": if let v = next, let s = Int(v) { cfg.slot = max(0, s); i += 1 }
        case "--position": if let v = next { cfg.position = v; i += 1 }
        default: break
        }
        i += 1
    }
    return cfg
}

struct KindStyle {
    let dotColor: NSColor
    let barColor: NSColor
    let defaultStatus: String
}

func styleForKind(_ kind: String) -> KindStyle {
    switch kind {
    case "blocked":
        return KindStyle(
            dotColor: NSColor(srgbRed: 0.95, green: 0.72, blue: 0.36, alpha: 1.0),
            barColor: NSColor(srgbRed: 0.90, green: 0.66, blue: 0.30, alpha: 1.0),
            defaultStatus: "等待确认"
        )
    case "error":
        return KindStyle(
            dotColor: NSColor(srgbRed: 0.95, green: 0.45, blue: 0.52, alpha: 1.0),
            barColor: NSColor(srgbRed: 0.90, green: 0.40, blue: 0.48, alpha: 1.0),
            defaultStatus: "执行出错"
        )
    default:
        return KindStyle(
            dotColor: NSColor(srgbRed: 0.40, green: 0.78, blue: 0.52, alpha: 1.0),
            barColor: NSColor(srgbRed: 0.33, green: 0.61, blue: 0.85, alpha: 1.0),
            defaultStatus: "已完成"
        )
    }
}

final class SlotLease {
    private static let dirPath = "/tmp/pi-terminal-attention-slots"
    private static let maxSlots = 6

    let slot: Int
    private let filePath: String?
    private let myPid = ProcessInfo.processInfo.processIdentifier

    init(explicitSlot: Int?) {
        if let fixed = explicitSlot {
            self.slot = fixed
            self.filePath = nil
            return
        }
        try? FileManager.default.createDirectory(atPath: Self.dirPath, withIntermediateDirectories: true)
        for idx in 0..<Self.maxSlots {
            let path = "\(Self.dirPath)/slot-\(idx).pid"
            if let existing = try? String(contentsOfFile: path, encoding: .utf8),
               let pid = Int32(existing.trimmingCharacters(in: .whitespacesAndNewlines)),
               pid > 0, kill(pid, 0) == 0 {
                continue
            }
            try? "\(myPid)\n".write(toFile: path, atomically: true, encoding: .utf8)
            self.slot = idx
            self.filePath = path
            return
        }
        self.slot = 0
        self.filePath = nil
    }

    func release() {
        guard let path = filePath,
              let existing = try? String(contentsOfFile: path, encoding: .utf8),
              let pid = Int32(existing.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid == myPid else { return }
        try? FileManager.default.removeItem(atPath: path)
    }
}

func focusGhosttyTty(_ tty: String) {
    let trimmed = tty.trimmingCharacters(in: .whitespacesAndNewlines)
    let script: String
    if trimmed.isEmpty {
        script = "tell application \"Ghostty\" to activate"
    } else {
        let escaped = trimmed
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        script = """
        tell application "Ghostty"
          activate
          repeat with w in windows
            repeat with tb in tabs of w
              repeat with t in terminals of tb
                try
                  if (tty of t) is "\(escaped)" then
                    activate window w
                    select tab tb
                    focus t
                    return "OK"
                  end if
                end try
              end repeat
            end repeat
          end repeat
        end tell
        """
    }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    proc.arguments = ["-e", script]
    try? proc.run()
}

final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class PillToastView: NSView {
    var onClick: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onDragStart: (() -> Void)?
    var onDragDelta: ((CGFloat) -> Void)?
    var onDragEnd: ((CGFloat, CGFloat) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    private let cardView: NSView
    private let progressFillView: NSView
    private let style: KindStyle
    private var trackingArea: NSTrackingArea?
    private let cardWidth: CGFloat

    private var dragStartScreen: NSPoint?
    private var lastSampleX: CGFloat = 0
    private var lastSampleTime: TimeInterval = 0
    private var velocityX: CGFloat = 0
    private var maxDragDistance: CGFloat = 0

    init(frame: NSRect, inset: CGFloat, cfg: Config) {
        self.style = styleForKind(cfg.kind)
        let cardRect = frame.insetBy(dx: inset, dy: inset)
        self.cardWidth = cardRect.width
        self.cardView = NSView(frame: cardRect)
        self.progressFillView = NSView(frame: NSRect(x: 0, y: 0, width: cardRect.width, height: 3.5))
        super.init(frame: frame)

        wantsLayer = true
        layer?.masksToBounds = false

        let bgColor = NSColor(srgbRed: 0.145, green: 0.165, blue: 0.196, alpha: 0.95)

        // Outer shadow host
        let shadowHost = NSView(frame: cardRect)
        shadowHost.wantsLayer = true
        shadowHost.layer?.cornerRadius = 26
        shadowHost.layer?.cornerCurve = .continuous
        shadowHost.layer?.backgroundColor = bgColor.cgColor
        shadowHost.layer?.shadowColor = NSColor.black.cgColor
        shadowHost.layer?.shadowOpacity = 0.36
        shadowHost.layer?.shadowRadius = 14
        shadowHost.layer?.shadowOffset = CGSize(width: 0, height: -5)
        addSubview(shadowHost)

        // Clipped dark charcoal pill card (no wash-out over light windows)
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 26
        cardView.layer?.cornerCurve = .continuous
        cardView.layer?.masksToBounds = true
        cardView.layer?.backgroundColor = bgColor.cgColor
        cardView.layer?.borderWidth = 1.0
        cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

        let cardH = cardView.bounds.height
        let cardW = cardView.bounds.width

        // Left square rounded avatar
        let avatarSize: CGFloat = 38
        let avatarRect = NSRect(x: 16, y: (cardH - avatarSize) / 2 + 1, width: avatarSize, height: avatarSize)
        if !cfg.iconPath.isEmpty, let img = NSImage(contentsOfFile: cfg.iconPath) {
            let avatar = NSView(frame: avatarRect)
            avatar.wantsLayer = true
            avatar.layer?.cornerRadius = 9
            avatar.layer?.cornerCurve = .continuous
            avatar.layer?.masksToBounds = true
            avatar.layer?.contents = img
            avatar.layer?.contentsGravity = .resizeAspectFill
            cardView.addSubview(avatar)
        } else {
            let fallback = NSView(frame: avatarRect)
            fallback.wantsLayer = true
            fallback.layer?.cornerRadius = 9
            fallback.layer?.cornerCurve = .continuous
            fallback.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            let piLabel = NSTextField(labelWithString: "π")
            piLabel.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
            piLabel.textColor = NSColor.white.withAlphaComponent(0.92)
            piLabel.alignment = .center
            piLabel.frame = NSRect(x: 0, y: 6, width: avatarSize, height: 26)
            fallback.addSubview(piLabel)
            cardView.addSubview(fallback)
        }

        // Right-aligned status indicator: "• 已完成"
        let statusStr = cfg.statusText.isEmpty ? style.defaultStatus : cfg.statusText
        let statusLabel = NSTextField(labelWithString: statusStr)
        statusLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        statusLabel.textColor = NSColor(srgbRed: 0.72, green: 0.76, blue: 0.82, alpha: 1.0)
        statusLabel.sizeToFit()

        let rightPad: CGFloat = 18
        let statusLabelW = statusLabel.frame.width
        let statusLabelX = cardW - rightPad - statusLabelW
        let topRowY = cardH - 31.0
        statusLabel.frame = NSRect(x: statusLabelX, y: topRowY, width: statusLabelW, height: 18)
        cardView.addSubview(statusLabel)

        let dotSize: CGFloat = 7.0
        let dotView = NSView(frame: NSRect(
            x: statusLabelX - dotSize - 6,
            y: topRowY + (18 - dotSize) / 2,
            width: dotSize,
            height: dotSize
        ))
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = dotSize / 2
        dotView.layer?.backgroundColor = style.dotColor.cgColor
        cardView.addSubview(dotView)

        // Top row left: crisp bright title + muted folder subtitle
        let textX: CGFloat = 66
        let topMaxW = max(80, dotView.frame.minX - textX - 10)

        let attributedTop = NSMutableAttributedString(
            string: cfg.title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 14.5, weight: .semibold),
                .foregroundColor: NSColor(srgbRed: 0.95, green: 0.97, blue: 0.99, alpha: 1.0),
            ]
        )
        if !cfg.subtitle.isEmpty {
            attributedTop.append(NSAttributedString(
                string: "  \(cfg.subtitle)",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .regular),
                    .foregroundColor: NSColor(srgbRed: 0.62, green: 0.66, blue: 0.73, alpha: 1.0),
                ]
            ))
        }

        let topLabel = NSTextField(labelWithAttributedString: attributedTop)
        topLabel.lineBreakMode = .byTruncatingTail
        topLabel.frame = NSRect(x: textX, y: topRowY, width: topMaxW, height: 19)
        cardView.addSubview(topLabel)

        // Second row: high-contrast single-line body
        let bodyMaxW = cardW - textX - rightPad
        let bodyLabel = NSTextField(labelWithString: cfg.body)
        bodyLabel.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        bodyLabel.textColor = NSColor(srgbRed: 0.84, green: 0.87, blue: 0.92, alpha: 1.0)
        bodyLabel.lineBreakMode = .byTruncatingTail
        bodyLabel.frame = NSRect(x: textX, y: 14, width: bodyMaxW, height: 18)
        cardView.addSubview(bodyLabel)

        // Bottom flush progress bar (as top-most subviews so never obscured)
        let barH: CGFloat = 3.5
        let trackView = NSView(frame: NSRect(x: 0, y: 0, width: cardW, height: barH))
        trackView.wantsLayer = true
        trackView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        cardView.addSubview(trackView)

        progressFillView.wantsLayer = true
        progressFillView.layer?.backgroundColor = style.barColor.cgColor
        cardView.addSubview(progressFillView)

        addSubview(cardView)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setProgress(_ value: CGFloat) {
        let clamped = max(0, min(1, value))
        progressFillView.frame = NSRect(x: 0, y: 0, width: cardWidth * clamped, height: 3.5)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        let ta = NSTrackingArea(
            rect: cardView.frame,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingArea = ta
    }

    override func mouseEntered(with event: NSEvent) {
        cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.30).cgColor
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard cardView.frame.contains(pt) else { return }
        let screenPt = NSEvent.mouseLocation
        dragStartScreen = screenPt
        lastSampleX = screenPt.x
        lastSampleTime = event.timestamp
        velocityX = 0
        maxDragDistance = 0
        onDragStart?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartScreen else { return }
        let nowPt = NSEvent.mouseLocation
        let dx = nowPt.x - start.x
        let dy = nowPt.y - start.y
        maxDragDistance = max(maxDragDistance, hypot(dx, dy))

        let dt = event.timestamp - lastSampleTime
        if dt > 0.001 {
            velocityX = (nowPt.x - lastSampleX) / CGFloat(dt)
            lastSampleX = nowPt.x
            lastSampleTime = event.timestamp
        }
        onDragDelta?(dx)
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = dragStartScreen else { return }
        dragStartScreen = nil
        let dx = NSEvent.mouseLocation.x - start.x
        if maxDragDistance < 6.0 {
            onClick?()
        } else {
            onDragEnd?(dx, velocityX)
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard cardView.frame.contains(pt) else { return }
        onDismiss?()
    }
}

final class HUDAppDelegate: NSObject, NSApplicationDelegate {
    let cfg: Config
    let lease: SlotLease
    var panel: HUDPanel!
    var toast: PillToastView!
    var timer: Timer?
    var remaining: Double
    var isHovered = false
    var isDragging = false
    var closing = false
    var targetFrame: NSRect = .zero

    init(cfg: Config) {
        self.cfg = cfg
        self.lease = SlotLease(explicitSlot: cfg.slot)
        self.remaining = cfg.duration
    }

    func pickScreen() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        if let s = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return s
        }
        return NSScreen.main ?? NSScreen.screens[0]
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let cardW: CGFloat = 432
        let cardH: CGFloat = 68
        let shadowPad: CGFloat = 22
        let winW = cardW + shadowPad * 2
        let winH = cardH + shadowPad * 2
        let stackGap: CGFloat = 10

        let screen = pickScreen()
        let visible = screen.visibleFrame
        let cardX = cfg.position == "top-center"
            ? visible.midX - cardW / 2
            : visible.maxX - cardW - 18
        let cardY = visible.maxY - cardH - 14 - CGFloat(lease.slot) * (cardH + stackGap)

        targetFrame = NSRect(x: cardX - shadowPad, y: cardY - shadowPad, width: winW, height: winH)
        let startFrame = cfg.position == "top-center"
            ? NSRect(x: targetFrame.origin.x, y: targetFrame.origin.y + 18, width: winW, height: winH)
            : NSRect(x: targetFrame.origin.x + 32, y: targetFrame.origin.y, width: winW, height: winH)

        panel = HUDPanel(
            contentRect: startFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.alphaValue = 0.0

        toast = PillToastView(frame: NSRect(x: 0, y: 0, width: winW, height: winH), inset: shadowPad, cfg: cfg)
        toast.onHoverChanged = { [weak self] hovered in self?.isHovered = hovered }
        toast.onDragStart = { [weak self] in self?.isDragging = true }
        toast.onDragDelta = { [weak self] dx in
            guard let self, !self.closing else { return }
            var frame = self.targetFrame
            frame.origin.x += dx >= 0 ? dx : dx * 0.22
            self.panel.setFrame(frame, display: true)
            self.panel.alphaValue = dx > 0 ? max(0.22, 1.0 - (dx / 200.0)) : 1.0
        }
        toast.onDragEnd = { [weak self] dx, vx in
            guard let self, !self.closing else { return }
            self.isDragging = false
            if dx >= 80.0 || (dx >= 24.0 && vx > 320.0) {
                self.dismiss(slideOffsetX: max(140.0, dx + 90.0), duration: 0.16)
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.20
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    self.panel.animator().setFrame(self.targetFrame, display: true)
                    self.panel.animator().alphaValue = 1.0
                }
            }
        }
        toast.onDismiss = { [weak self] in self?.dismiss() }
        toast.onClick = { [weak self] in
            guard let self else { return }
            self.isDragging = false
            focusGhosttyTty(self.cfg.tty)
            self.dismiss()
        }
        panel.contentView = toast
        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1.0
        }

        let tick: Double = 1.0 / 60.0
        timer = Timer.scheduledTimer(withTimeInterval: tick, repeats: true) { [weak self] _ in
            guard let self, !self.closing else { return }
            if self.isHovered || self.isDragging { return }
            self.remaining -= tick
            self.toast.setProgress(CGFloat(self.remaining / self.cfg.duration))
            if self.remaining <= 0 {
                self.dismiss()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        lease.release()
    }

    func dismiss(slideOffsetX: CGFloat? = nil, duration: Double = 0.18) {
        guard !closing else { return }
        closing = true
        timer?.invalidate()
        timer = nil
        lease.release()

        let endFrame: NSRect
        if let dx = slideOffsetX {
            endFrame = NSRect(x: targetFrame.origin.x + dx, y: targetFrame.origin.y, width: targetFrame.width, height: targetFrame.height)
        } else if cfg.position == "top-center" {
            endFrame = NSRect(x: targetFrame.origin.x, y: targetFrame.origin.y + 14, width: targetFrame.width, height: targetFrame.height)
        } else {
            endFrame = NSRect(x: targetFrame.origin.x + 28, y: targetFrame.origin.y, width: targetFrame.width, height: targetFrame.height)
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(endFrame, display: true)
            panel.animator().alphaValue = 0.0
        }, completionHandler: {
            NSApp.terminate(nil)
        })
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = HUDAppDelegate(cfg: parseArgs())
app.delegate = delegate
app.run()
