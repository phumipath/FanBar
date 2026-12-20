import AppKit

@MainActor
public final class GoldenGateController {
    public static let shared = GoldenGateController()

    private let enabledKey = "com.fanbar.goldengate.enabled"
    private(set) var isRunning = false

    /// Closure ให้ฝั่ง GoldenGate กดย้อนกลับไปสั่งเปลี่ยนโหมดพัดลมใน FanBar ได้
    public var onRequestToggleMode: (() -> Void)?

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

    private init() {}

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
        let button = NSButton(title: "--°C · -- RPM", target: self, action: #selector(handleTouchBarTap))
        button.bezelStyle = .rounded
        self.touchBarButton = button
    }

    private func teardownGoldenGateUI() {
        touchBarButton = nil
    }

    @objc private func handleTouchBarTap() {
        onRequestToggleMode?()
    }
}
