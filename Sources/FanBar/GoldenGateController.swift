import AppKit

public final class GoldenGateController {
    public static let shared = GoldenGateController()

    private let enabledKey = "com.fanbar.goldengate.enabled"
    private(set) var isRunning = false

    /// Closure ให้ฝั่ง GoldenGate กดย้อนกลับไปสั่งเปลี่ยนโหมดพัดลมใน FanBar ได้
    public var onRequestToggleMode: (() -> Void)?

    private var touchBarButton: NSButton?
    // TODO: ใส่ตัวแปร DFRElement / NSTouchBar ของ GoldenGate ที่คุณเขียนไว้ตรงนี้

    public var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            newValue ? start() : stop()
        }
    }

    private init() {}

    public func start() {
        guard !isRunning else { return }
        isRunning = true

        // 1. สร้าง UI หรือลงทะเบียน Control Strip / Touch Bar ของ GoldenGate
        setupGoldenGateUI()
        print("[GoldenGate] Touch Bar add-on started")
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false

        // 2. ถอดแถบ Touch Bar / Control Strip ออกจากระบบเพื่อคืนพื้นที่
        teardownGoldenGateUI()
        print("[GoldenGate] Touch Bar add-on stopped")
    }

    public func update(metrics: GoldenGateMetrics) {
        guard isRunning else { return }
        DispatchQueue.main.async { [weak self] in
            self?.touchBarButton?.title = metrics.touchBarSummary
            // TODO: อัปเดต Sparkline หรือ View อื่น ๆ ของ GoldenGate ตรงนี้
        }
    }

    private func setupGoldenGateUI() {
        let button = NSButton(title: "--°C · -- RPM", target: self, action: #selector(handleTouchBarTap))
        button.bezelStyle = .rounded
        self.touchBarButton = button

        // เรียกโค้ดสร้าง Touch Bar / DFRElement ของ GoldenGate ตรงนี้
    }

    private func teardownGoldenGateUI() {
        touchBarButton = nil
        // เรียกโค้ดซ่อน/ลบ DFRElement ของ GoldenGate ตรงนี้
    }

    @objc private func handleTouchBarTap() {
        onRequestToggleMode?()
    }
}
