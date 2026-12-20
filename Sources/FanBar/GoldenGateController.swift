import AppKit
import Darwin

private extension NSTouchBarItem.Identifier {
    static let goldenGateTray = NSTouchBarItem.Identifier("com.fanbar.goldengate.tray")
    static let goldenGateMetrics = NSTouchBarItem.Identifier("com.fanbar.goldengate.metrics")
    static let goldenGateMode = NSTouchBarItem.Identifier("com.fanbar.goldengate.mode")
    static let goldenGateClose = NSTouchBarItem.Identifier("com.fanbar.goldengate.close")
}

private enum DFRBridge {
    private typealias SetPresenceFn = @convention(c) (CFString, Bool) -> Void

    private static let setControlStripPresenceFn: SetPresenceFn? = {
        let path = "/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation"
        guard let handle = dlopen(path, RTLD_NOW),
              let sym = dlsym(handle, "DFRElementSetControlStripPresenceForIdentifier") else {
            return nil
        }
        return unsafeBitCast(sym, to: SetPresenceFn.self)
    }()

    static func setControlStripPresence(_ identifier: NSTouchBarItem.Identifier, present: Bool) {
        setControlStripPresenceFn?(identifier.rawValue as CFString, present)
    }

    static func addSystemTrayItem(_ item: NSTouchBarItem) {
        let sel = NSSelectorFromString("addSystemTrayItem:")
        if NSTouchBarItem.responds(to: sel) {
            NSTouchBarItem.perform(sel, with: item)
        }
    }

    static func removeSystemTrayItem(_ item: NSTouchBarItem) {
        let sel = NSSelectorFromString("removeSystemTrayItem:")
        if NSTouchBarItem.responds(to: sel) {
            NSTouchBarItem.perform(sel, with: item)
        }
    }

    static func presentSystemModalTouchBar(_ touchBar: NSTouchBar, systemTrayItemIdentifier: NSTouchBarItem.Identifier) {
        let sel = NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")
        guard NSTouchBar.responds(to: sel),
              let method = class_getClassMethod(NSTouchBar.self, sel) else {
            return
        }
        typealias PresentFn = @convention(c) (AnyClass, Selector, NSTouchBar, NSString) -> Void
        let imp = method_getImplementation(method)
        let fn = unsafeBitCast(imp, to: PresentFn.self)
        fn(NSTouchBar.self, sel, touchBar, systemTrayItemIdentifier.rawValue as NSString)
    }

    static func dismissSystemModalTouchBar(_ touchBar: NSTouchBar) {
        let sel = NSSelectorFromString("dismissSystemModalTouchBar:")
        if NSTouchBar.responds(to: sel) {
            NSTouchBar.perform(sel, with: touchBar)
        }
    }
}

@MainActor
public final class GoldenGateController: NSObject {
    public static let shared = GoldenGateController()

    private let enabledKey = "com.fanbar.goldengate.enabled"
    private let statusFilePath = "/tmp/fanbar_status.txt"
    private(set) var isRunning = false
    private var isModalPresented = false

    public var onRequestToggleMode: (() -> Void)?

    private var trayItem: NSCustomTouchBarItem?
    private var modalTouchBar: NSTouchBar?
    private var metricsLabel: NSTextField?
    private var modeButton: NSButton?
    private var lastMetrics = GoldenGateMetrics(cpuTemp: nil, fanRPM: nil, powerWatts: nil, modeName: "automatic")

    public var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: enabledKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            newValue ? start() : stop()
        }
    }

    private override init() {
        super.init()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        setupControlStripTray()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        teardownGoldenGateUI()
    }

    public func update(metrics: GoldenGateMetrics) {
        lastMetrics = metrics
        guard isRunning else { return }
        let summary = metrics.touchBarSummary
        metricsLabel?.stringValue = summary
        modeButton?.title = displayModeTitle(for: metrics.modeName)
        try? summary.write(toFile: statusFilePath, atomically: true, encoding: .utf8)
    }

    public func showTouchBar() {
        guard isRunning else { return }
        if modalTouchBar == nil {
            let bar = NSTouchBar()
            bar.delegate = self
            bar.defaultItemIdentifiers = [
                .goldenGateMetrics,
                .flexibleSpace,
                .goldenGateMode,
                .goldenGateClose
            ]
            modalTouchBar = bar
        }
        guard let bar = modalTouchBar else { return }
        DFRBridge.presentSystemModalTouchBar(bar, systemTrayItemIdentifier: .goldenGateTray)
        isModalPresented = true
        update(metrics: lastMetrics)
    }

    public func dismissTouchBar() {
        guard let bar = modalTouchBar else { return }
        DFRBridge.dismissSystemModalTouchBar(bar)
        isModalPresented = false
    }

    private func setupControlStripTray() {
        let item = NSCustomTouchBarItem(identifier: .goldenGateTray)
        let image = makeBridgeTemplateIcon()
        let button = NSButton(image: image, target: self, action: #selector(handleTrayTap))
        button.bezelStyle = .rounded
        item.view = button
        trayItem = item

        DFRBridge.addSystemTrayItem(item)
        DFRBridge.setControlStripPresence(.goldenGateTray, present: true)
    }

    private func teardownGoldenGateUI() {
        if isModalPresented {
            dismissTouchBar()
        }
        if let item = trayItem {
            DFRBridge.setControlStripPresence(.goldenGateTray, present: false)
            DFRBridge.removeSystemTrayItem(item)
        }
        trayItem = nil
        modalTouchBar = nil
        metricsLabel = nil
        modeButton = nil
    }

    private func displayModeTitle(for rawMode: String) -> String {
        let lower = rawMode.lowercased()
        if lower.contains("automatic") {
            return "Auto"
        }
        if lower.contains("temperaturecurve") {
            return "Curve"
        }
        if lower.contains("fixed") {
            return "Fixed"
        }
        return rawMode
    }

    private func makeBridgeTemplateIcon() -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.labelColor.setStroke()
            let deck = NSBezierPath()
            deck.lineWidth = 1.6
            deck.move(to: NSPoint(x: 1, y: 5))
            deck.line(to: NSPoint(x: rect.width - 1, y: 5))
            deck.stroke()

            let leftTower = NSBezierPath()
            leftTower.lineWidth = 1.6
            leftTower.move(to: NSPoint(x: 6.5, y: 2))
            leftTower.line(to: NSPoint(x: 6.5, y: 15))
            leftTower.stroke()

            let rightTower = NSBezierPath()
            rightTower.lineWidth = 1.6
            rightTower.move(to: NSPoint(x: 15.5, y: 2))
            rightTower.line(to: NSPoint(x: 15.5, y: 15))
            rightTower.stroke()

            let cables = NSBezierPath()
            cables.lineWidth = 1.2
            cables.move(to: NSPoint(x: 1, y: 5.5))
            cables.curve(to: NSPoint(x: 6.5, y: 14), controlPoint1: NSPoint(x: 3.5, y: 6.5), controlPoint2: NSPoint(x: 5.2, y: 10.5))
            cables.curve(to: NSPoint(x: 15.5, y: 14), controlPoint1: NSPoint(x: 8.5, y: 7.5), controlPoint2: NSPoint(x: 13.5, y: 7.5))
            cables.curve(to: NSPoint(x: rect.width - 1, y: 5.5), controlPoint1: NSPoint(x: 16.8, y: 10.5), controlPoint2: NSPoint(x: 18.5, y: 6.5))
            cables.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    @objc private func handleTrayTap() {
        if isModalPresented {
            dismissTouchBar()
        } else {
            showTouchBar()
        }
    }

    @objc private func handleTouchBarTap() {
        onRequestToggleMode?()
    }

    @objc private func handleCloseTap() {
        dismissTouchBar()
    }
}

extension GoldenGateController: NSTouchBarDelegate {
    public func touchBar(
        _ touchBar: NSTouchBar,
        makeItemForIdentifier identifier: NSTouchBarItem.Identifier
    ) -> NSTouchBarItem? {
        switch identifier {
        case .goldenGateMetrics:
            let item = NSCustomTouchBarItem(identifier: identifier)
            let label = NSTextField(labelWithString: lastMetrics.touchBarSummary)
            label.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
            label.textColor = .labelColor
            label.lineBreakMode = .byTruncatingTail
            item.view = label
            metricsLabel = label
            return item

        case .goldenGateMode:
            let item = NSCustomTouchBarItem(identifier: identifier)
            let button = NSButton(
                title: displayModeTitle(for: lastMetrics.modeName),
                target: self,
                action: #selector(handleTouchBarTap)
            )
            button.bezelStyle = .rounded
            item.view = button
            modeButton = button
            return item

        case .goldenGateClose:
            let item = NSCustomTouchBarItem(identifier: identifier)
            let button = NSButton(
                title: "×",
                target: self,
                action: #selector(handleCloseTap)
            )
            button.bezelStyle = .rounded
            item.view = button
            return item

        default:
            return nil
        }
    }
}
