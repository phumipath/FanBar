import AppKit

private extension NSTouchBarItem.Identifier {
    static let goldenGateMetrics = NSTouchBarItem.Identifier("com.fanbar.goldengate.metrics")
}

@MainActor
public final class GoldenGateController: NSObject {
    public static let shared = GoldenGateController()

    private let enabledKey = "com.fanbar.goldengate.enabled"
    private(set) var isRunning = false

    /// Closure ให้ฝั่ง GoldenGate กดย้อนกลับไปสั่งเปลี่ยนโหมดพัดลมใน FanBar ได้
    public var onRequestToggleMode: (() -> Void)?

    private var touchBar: NSTouchBar?
    private var touchBarButton: NSButton?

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
        setupGoldenGateUI()
        print("[GoldenGate] Touch Bar add-on started")
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        teardownGoldenGateUI()
        print("[GoldenGate] Touch Bar add-on stopped")
    }

    public func update(metrics: GoldenGateMetrics) {
        guard isRunning else { return }
        touchBarButton?.title = metrics.touchBarSummary
    }

    private func setupGoldenGateUI() {
        let bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = [.goldenGateMetrics]
        self.touchBar = bar

        // ผูก Touch Bar เข้ากับหน้าต่าง/แอปของ FanBar
        NSApp.touchBar = bar
    }

    private func teardownGoldenGateUI() {
        if NSApp.touchBar === touchBar {
            NSApp.touchBar = nil
        }
        touchBar = nil
        touchBarButton = nil
    }

    @objc private func handleTouchBarTap() {
        onRequestToggleMode?()
    }
}

extension GoldenGateController: NSTouchBarDelegate {
    public func touchBar(
        _ touchBar: NSTouchBar,
        makeItemForIdentifier identifier: NSTouchBarItem.Identifier
    ) -> NSTouchBarItem? {
        guard identifier == .goldenGateMetrics else { return nil }
        let item = NSCustomTouchBarItem(identifier: identifier)
        let button = NSButton(
            title: "--°C · -- RPM",
            target: self,
            action: #selector(handleTouchBarTap)
        )
        button.bezelStyle = .rounded
        item.view = button
        self.touchBarButton = button
        return item
    }
}
