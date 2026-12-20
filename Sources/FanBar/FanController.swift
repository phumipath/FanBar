// swiftlint:disable file_length type_body_length
// Legacy size debt: split this file before removing the disable above.
import AppKit
import FanBarShared
import Foundation
import UserNotifications
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Determines whether launchd still points at the current embedded helper.
/// Moving an app invalidates a BundleProgram registration just as surely as
/// replacing its helper binary, even when the build number stays unchanged.
enum HelperMigrationPolicy {
    static func requiresMigration(
        currentBuildVersion: String,
        currentBundlePath: String,
        savedBuildVersion: String?,
        savedBundlePath: String?
    ) -> Bool {
        savedBuildVersion != currentBuildVersion || savedBundlePath != currentBundlePath
    }
}

@MainActor
final class FanController: ObservableObject {
    enum AutomaticRestoreDuration: Int, CaseIterable, Identifiable {
        case fifteenMinutes = 900
        case thirtyMinutes = 1_800
        case oneHour = 3_600
        case never = 0

        var id: Int { rawValue }

        var title: String {
            switch self {
            case .fifteenMinutes: fanBarText("15 分钟", "15 minutes")
            case .thirtyMinutes: fanBarText("30 分钟", "30 minutes")
            case .oneHour: fanBarText("1 小时", "1 hour")
            case .never: fanBarText("不自动恢复", "Never")
            }
        }
    }

    enum Mode: Equatable {
        case automatic
        /// Temperature-curve control using the selected panel cooling preset’s curve.
        case temperatureCurve
        case fixed(Int)
    }

    /// Drives the menu-bar icon animation for user-visible mode switches.
    /// Silent re-applies (e.g. after wake) never emit these signals.
    enum SwitchFeedbackSignal: Equatable {
        case began
        case ended(successfully: Bool)
    }

    /// Feedback scoped to the mode controls. The global header keeps the same
    /// message as a fallback, while this state lets the menu present it beside
    /// the preset that caused the action.
    struct ModeActionFeedback: Equatable {
        enum Kind: Equatable {
            case inProgress
            case failure
        }

        /// What the failure banner's one button does.
        enum Recovery: Equatable {
            case retry(RetryTarget)
            case openHelperSettings
            case enableHelper
            case chooseTemperatureSource
        }

        enum RetryTarget: Equatable {
            case preset(CoolingPresetID)
            case fixed(Int)
            case restore
        }

        let kind: Kind
        /// The complete sentence, error included: the CLI and the status line use it.
        private let localizedMessage: LocalizedControlText
        var message: String { localizedMessage.text }
        /// The banner's first line, said in terms of the result.
        private let localizedTitle: LocalizedControlText?
        var title: String { localizedTitle?.text ?? message }
        /// The banner's second line: who is driving the fans now.
        private let localizedSafety: LocalizedControlText?
        var safety: String? { localizedSafety?.text }
        /// The fans were left where the user did not want them.
        let isRisk: Bool
        let recovery: Recovery?
        /// The underlying error, kept for the details popover and bug reports.
        let detail: String?
        /// Connection failures can be resolved from Login Items settings.
        var offersHelperSettings: Bool { recovery == .openHelperSettings }

        init(kind: Kind, message: String, offersHelperSettings: Bool = false) {
            self.init(
                kind: kind,
                localizedMessage: LocalizedControlText { message },
                offersHelperSettings: offersHelperSettings
            )
        }

        init(kind: Kind, localizedMessage: LocalizedControlText, offersHelperSettings: Bool = false) {
            self.init(
                kind: kind,
                localizedMessage: localizedMessage,
                recovery: offersHelperSettings ? .openHelperSettings : nil
            )
        }

        init(
            kind: Kind,
            localizedMessage: LocalizedControlText,
            title: LocalizedControlText? = nil,
            safety: LocalizedControlText? = nil,
            isRisk: Bool = false,
            recovery: Recovery? = nil,
            detail: String? = nil
        ) {
            self.kind = kind
            self.localizedMessage = localizedMessage
            localizedTitle = title
            localizedSafety = safety
            self.isRisk = isRisk
            self.recovery = recovery
            self.detail = detail
        }
    }

    enum HelperState: Equatable {
        case enabled
        case requiresApproval
        case notRegistered
        case unavailable

        var title: String {
            switch self {
            case .enabled: fanBarText("控制服务已启用", "Control service enabled")
            case .requiresApproval: fanBarText("等待系统批准控制服务", "Waiting for control service approval")
            case .notRegistered: fanBarText("尚未启用控制服务", "Control service is not enabled")
            case .unavailable: fanBarText("应用包缺少控制服务", "Control service is missing from the app bundle")
            }
        }
    }

    @Published private(set) var compatibilityObservation: CompatibilityObservation?
    @Published private(set) var manualControlEvidence: CompatibilityControlEvidence = .unverified {
        didSet { persistCompatibilityControlEvidence() }
    }

    @Published private(set) var curveControlEvidence: CompatibilityControlEvidence = .unverified {
        didSet { persistCompatibilityControlEvidence() }
    }

    @Published private(set) var manualControlFailure: CompatibilityControlFailure?
    @Published private(set) var curveControlFailure: CompatibilityControlFailure?

    @Published private(set) var controlEvidenceRecordedAt: Date?
    private let compatibilityHistoryStore: CompatibilityControlHistoryStore?
    private var isLoadingControlHistory = true
    @Published private(set) var isTestingCompatibilityControl = false
    @Published private(set) var compatibilityControlNeedsRestore = false
    @Published private var compatibilityControlText: LocalizedControlText?
    var compatibilityControlMessage: String? { compatibilityControlText?.text }
    private var compatibilityControlTask: Task<Void, Never>?
    lazy var compatibilityDevice = CompatibilityDevice.current(helperVersion: helperBuildVersion)

    @Published private(set) var fans: [FanReading] = []
    @Published private(set) var mode: Mode = .automatic
    @Published private var messageText = LocalizedControlText { fanBarText("正在读取风扇…", "Reading fans…") }
    var message: String { messageText.text }
    @Published private(set) var isAvailable = false
    @Published private(set) var isBusy = false
    @Published private(set) var helperState: HelperState = .notRegistered
    @Published private(set) var temperatureHistory: [ThermalReading] = []
    @Published private(set) var usage = SystemUsage()
    @Published private(set) var cpuHistory: [Double] = []
    @Published private(set) var memoryHistory: [Double] = []
    @Published private(set) var gpuHistory: [Double] = []
    private(set) var menuBarThermalResources = MenuBarThermalResources()
    @Published private(set) var topApps: TopAppsSnapshot?
    @Published private(set) var launchAtLoginEnabled = false
    @Published private(set) var launchAtLoginRequiresApproval = false
    @Published private(set) var defaultAutomaticRestoreDuration: AutomaticRestoreDuration = .thirtyMinutes
    @Published private(set) var automaticRestoreDuration: AutomaticRestoreDuration = .thirtyMinutes
    @Published private(set) var automaticRestoreDeadline: Date?
    @Published private(set) var curveTemperatureCelsius: Double?
    @Published private(set) var curveOutputFraction: Float?
    @Published private(set) var curveProfile: FanCurveProfile
    @Published private(set) var curveCoolingPreset: CoolingPresetID
    private var curvePresetSlots: [FanCoolingPreset: FanCurveProfile]
    @Published private(set) var customPresets: [CustomCoolingPreset]
    @Published private(set) var startupCoolingPreset: CoolingPresetID?
    @Published private(set) var highTemperatureNotificationsEnabled: Bool
    @Published private(set) var customFixedRPM: Int?

    @Published private(set) var highTemperatureThresholdCelsius = ThermalAlertSettings.thresholdCelsius
    @Published private(set) var highTemperatureAlertSound = ThermalAlertSettings.sound
    @Published private(set) var isRequestingHighTemperatureNotificationPermission = false
    @Published var memoryPressureNotificationsEnabled: Bool
    @Published var memoryPressureAlertSensitivity = MemoryPressureAlertSensitivity.load()
    @Published var memoryPressureAlertSound = MemoryPressureAlertSettings.sound()
    @Published var isRequestingMemoryAlertPermission = false
    @Published var criticalMemoryPressureAlert: MemoryPressureAssessment?
    @Published var topMemoryAppForBanner: TopMemoryApp?
    @Published private(set) var switchFeedback: SwitchFeedbackSignal?
    @Published private(set) var modeActionFeedback: ModeActionFeedback?
    @Published private(set) var controlNotice: ControlNotice?
    @Published private(set) var manualControlUnsupported = false
    @Published private(set) var handBackRemindersEnabled = HandBackNotification.remindersEnabled
    private(set) var isPanelVisible = false
    var showPanel: (() -> Void)?
    var onOpenActivityMonitor: () -> Void = ActivityMonitorLauncher.open
    var onRevealInFinder: (String) -> Void = ActivityMonitorLauncher.revealInFinder(path:)

    var curveOutputSummary: String? {
        guard let fraction = curveOutputFraction,
              let range = Self.curveTargetRange(fraction: fraction, fans: fans) else {
            return nil
        }
        let minimum = range.lowerBound
        let maximum = range.upperBound
        let rpm = minimum == maximum
            ? fanBarFormat("%@ RPM", "%@ RPM", FanBarNumberFormatter.grouped(minimum))
            : fanBarFormat(
                "%@–%@ RPM",
                "%@–%@ RPM",
                FanBarNumberFormatter.grouped(minimum),
                FanBarNumberFormatter.grouped(maximum)
            )
        return fanBarFormat(
            "目标 %@（曲线输出 %.0f%%）",
            "Target %@ (curve output %.0f%%)",
            rpm,
            fraction * 100
        )
    }

    nonisolated static func curveTargetRange(
        fraction: Float,
        fans: [FanReading]
    ) -> ClosedRange<Int>? {
        let targets = fans.map {
            Int(FanCoolingTarget.targetRPM(
                fraction: fraction,
                minimum: Float($0.minimumRPM),
                maximum: Float($0.maximumRPM)
            ))
        }
        guard let minimum = targets.min(), let maximum = targets.max() else {
            return nil
        }
        return minimum...maximum
    }

    private let makeReadingSource: () throws -> FanReadingSource
    private let makeDiagnosticSource: @Sendable () throws -> FanReadingSource
    private let queryRunningHelperBuild: @Sendable () async -> HelperBuildQuery
    private var localClient: FanReadingSource?
    private let helperClient: any FanControlClient
    private let helperService = FanBarServiceManager()
    private let loginItemService = FanBarLoginItemManager()
    private var refreshTimer: Timer?
    let temperatureLog = TemperatureLogRecorder()
    private var diagnosticSamples: [DiagnosticSample] = []
    private let widgetSnapshotDestination: WidgetSnapshotDestination
    private var lastWidgetTimelineReloadDate: Date?
    private var lastWidgetSnapshotPublishDate: Date?
    private var lastPublishedWidgetSnapshot: FanBarWidgetSnapshot?
    private var automaticRestoreTask: Task<Void, Never>?
    private var automaticRestoreWarningTask: Task<Void, Never>?
    private var requestedHandBackNotificationPermission = false
    private var curveUpdateTask: Task<Void, Never>?
    private var handBackTask: Task<Void, Never>?
    private var pendingCurveHardwareApply = false
    private var curveMissingTemperatureSamples = 0
    private var curveLockoutBreaker = SMCWriteLockoutBreaker()
    private lazy var smcLockoutRetrier = makeSMCLockoutRetrier()
    private let systemPowerRuntime: SystemPowerRuntime
    private var powerObserver: AnyObject?
    private var localeObserver: NotificationObserverToken?
    private var sleepCoordinator = SystemPowerSleepCoordinator()
    var isPausedForSleep: Bool { sleepCoordinator.isPausedForSleep }
    private var reapplyTask: Task<Void, Never>?
    private var helperMigrationAttempted = false
    private var isMigratingHelper = false
    private let startupPresetRuntime: StartupPresetRuntime
    private let startupPresetDefaults: UserDefaults?
    private var startupPresetCoordinator = StartupPresetCoordinator()
    private var highTemperatureNotificationRequestID = 0
    private var thermalAlertMonitor = ThermalAlertMonitor(
        thresholdCelsius: ThermalAlertSettings.thresholdCelsius
    )
    private var thermalAlertSoundGate = ThermalAlertSoundGate()
    var memoryPressureNotificationRequestID = 0
    var memoryPressureDeliveryGeneration = 0
    var memoryPressureAlertMonitor = MemoryPressureAlertMonitor(
        sensitivity: MemoryPressureAlertSensitivity.load()
    )
    var memoryPressureAlertSoundGate = ThermalAlertSoundGate(
        cooldown: MemoryPressureAlertSettings.soundCooldown
    )
    var memoryPressureEventSource: MemoryPressureEventSource?
    var memoryBannerTopAppGeneration = 0
    var lastMemoryBannerTopAppRefresh: Date?
    let readTopMemoryApps: @Sendable () -> [TopMemoryApp]
    let notificationCenter: UNUserNotificationCenter?
    private let notificationDelegate = ThermalNotificationDelegate()
    private let fixedRPMDefaults: UserDefaults?
    private let automaticRestoreTestInterval: TimeInterval?
    private let maximumTemperatureSamples = 2_000
    private static let temperatureHistorySaveInterval: TimeInterval = 30
    private var lastTemperatureHistorySaveDate: Date?
    private let readUsage: () -> SystemUsage
    let readMemoryPressureUsage: (SystemUsage, MemoryPressureLevel, Date) -> SystemUsage
    private let topAppsReader = TopAppsReader()
    let topAppsQueue = DispatchQueue(label: "local.fanbar.top-apps", qos: .utility)
    private var isSamplingTopApps = false
    private var topAppsGeneration = 0
    nonisolated static let usageHistorySampleCount = 30

    private static func appendUsage(_ value: Double?, to history: inout [Double]) {
        guard let value else { return }
        history.append(value)
        if history.count > usageHistorySampleCount {
            history.removeFirst(history.count - usageHistorySampleCount)
        }
    }

    private let automaticRestorePreferenceKey = "fanbar.automaticRestoreDuration"
    private let helperBuildVersionPreferenceKey = "fanbar.helperBuildVersion"
    private let helperBundlePathPreferenceKey = "fanbar.helperBundlePath"
    private let helperBuildVersion: String
    private let helperBundlePath: String

    var isManualStatus: Bool {
        mode != .automatic
    }

    enum WidgetSnapshotDestination {
        case sharedContainer
        case directory(URL)
        case disabled

        var usesSharedContainer: Bool {
            if case .sharedContainer = self { return true }
            return false
        }
    }

    // swiftlint:disable:next function_body_length
    init(
        automaticRestoreTestInterval: TimeInterval? = nil,
        fixedRPMDefaults: UserDefaults? = .standard,
        notificationCenter: UNUserNotificationCenter? = UNUserNotificationCenter.current(),
        widgetSnapshotDestination: WidgetSnapshotDestination = .sharedContainer,
        makeReadingSource: @escaping () throws -> FanReadingSource = { try SMCClient() },
        makeDiagnosticSource: @escaping @Sendable () throws -> FanReadingSource = { try SMCClient() },
        queryRunningHelperBuild: @escaping @Sendable () async -> HelperBuildQuery = { await HelperClient.queryRunningBuild() },
        compatibilityHistoryStore: CompatibilityControlHistoryStore? = nil,
        readUsage: (() -> SystemUsage)? = nil,
        refreshInterval: TimeInterval? = 2,
        startupPresetRuntime: StartupPresetRuntime = StartupPresetRuntime(),
        helperClient: any FanControlClient = HelperClient(),
        systemPowerRuntime: SystemPowerRuntime? = nil,
        observeMemoryPressure: Bool = true,
        readTopMemoryApps: (@Sendable () -> [TopMemoryApp])? = nil
    ) {
        self.helperClient = helperClient
        self.systemPowerRuntime = SystemPowerRuntime.resolved(
            explicit: systemPowerRuntime,
            liveByDefault: widgetSnapshotDestination.usesSharedContainer
        )
        let usageReaders = SystemUsageReaders.make(customReadUsage: readUsage)
        self.readUsage = usageReaders.readUsage
        readMemoryPressureUsage = usageReaders.readMemoryPressureUsage
        self.readTopMemoryApps = readTopMemoryApps ?? { TopAppsReader.topMemoryApps(limit: 2) }
        self.makeReadingSource = makeReadingSource
        self.makeDiagnosticSource = makeDiagnosticSource
        self.queryRunningHelperBuild = queryRunningHelperBuild
        self.startupPresetRuntime = startupPresetRuntime
        helperMigrationAttempted = startupPresetRuntime.skipHelperMigration
        startupPresetDefaults = StartupPresetPreferences.resolvedDefaults(
            explicit: startupPresetRuntime.defaults,
            persistToStandardDefaults: widgetSnapshotDestination.usesSharedContainer
        )
        if let compatibilityHistoryStore {
            self.compatibilityHistoryStore = compatibilityHistoryStore
        } else if case .sharedContainer = widgetSnapshotDestination {
            self.compatibilityHistoryStore = CompatibilityControlHistoryStore(defaults: .standard)
        } else {
            self.compatibilityHistoryStore = nil
        }
        self.fixedRPMDefaults = fixedRPMDefaults
        customFixedRPM = FixedRPMPreference.load(from: fixedRPMDefaults)
        self.automaticRestoreTestInterval = automaticRestoreTestInterval
        self.notificationCenter = notificationCenter
        self.widgetSnapshotDestination = widgetSnapshotDestination
        CoolingPresetPreferences.migrateIfNeeded()
        let curveSnapshot = FanCurvePreferences.load()
        curveProfile = curveSnapshot.profile
        curveCoolingPreset = curveSnapshot.selection
        curvePresetSlots = curveSnapshot.slots
        customPresets = curveSnapshot.customPresets
        let availablePresets = FanCoolingPreset.allCases.map { CoolingPresetID.builtIn($0) }
            + curveSnapshot.customPresets.map { CoolingPresetID.custom($0.id) }
        startupCoolingPreset = StartupPresetPreferences.load(
            available: availablePresets,
            defaults: self.startupPresetDefaults
        )
        highTemperatureNotificationsEnabled = UserDefaults.standard.bool(
            forKey: ThermalAlertSettings.notificationsEnabledKey
        )
        memoryPressureNotificationsEnabled = MemoryPressureAlertSettings.isEnabled()
        helperBuildVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "unknown"
        helperBundlePath = Bundle.main.bundleURL
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        let historyDevice = CompatibilityDevice.current(helperVersion: helperBuildVersion)
        let recoversFromReceipts: Bool
        if case .sharedContainer = widgetSnapshotDestination {
            recoversFromReceipts = true
        } else {
            recoversFromReceipts = false
        }
        let savedHistory = self.compatibilityHistoryStore.flatMap { store in
            Self.loadControlHistory(for: historyDevice, store: store, recoversFromReceipts: recoversFromReceipts) {
                try CompatibilityReceiptStore().receipts()
            }
        }
        if let saved = savedHistory {
            manualControlFailure = saved.manualFailure
            curveControlFailure = saved.curveFailure
            manualControlEvidence = saved.manual
            curveControlEvidence = saved.curve
            controlEvidenceRecordedAt = saved.recordedAt
            manualControlUnsupported = saved.indicatesMissingFanModeKey
        }
        isLoadingControlHistory = false
        if case .disabled = widgetSnapshotDestination {
            temperatureHistory = []
        } else {
            temperatureHistory = TemperatureHistoryStore.load()
        }
        if let savedValue = UserDefaults.standard.object(
            forKey: automaticRestorePreferenceKey
        ) as? Int,
            let savedDuration = AutomaticRestoreDuration(rawValue: savedValue) {
            defaultAutomaticRestoreDuration = savedDuration
            automaticRestoreDuration = savedDuration
        }
        notificationCenter?.delegate = notificationDelegate
        notificationDelegate.onResponse = { [weak self] actionIdentifier, requestIdentifier, topAppPath in
            Task { @MainActor in
                self?.handleNotificationResponse(
                    action: actionIdentifier,
                    request: requestIdentifier,
                    topAppPath: topAppPath
                )
            }
        }
        if observeMemoryPressure, readUsage == nil, refreshInterval != nil {
            memoryPressureEventSource = MemoryPressureEventSource { [weak self] level in
                Task { @MainActor in
                    self?.handleKernelMemoryPressureEvent(level)
                }
            }
        }
        refreshHelperStatus()
        refreshLaunchAtLoginStatus()
        refresh()
        if let refreshInterval {
            refreshTimer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        }
        helperClient.onConnectionReset = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.scheduleReapplyCurrentMode(after: min(1, self.systemPowerRuntime.reapplyDelay))
            }
        }
        powerObserver = self.systemPowerRuntime.startObserver { [weak self] event in
            self?.handleSystemPowerEvent(event)
        }
        localeObserver = NotificationObserverToken(
            name: NSLocale.currentLocaleDidChangeNotification
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshDisplayPreferences() }
        }

        // --- เชื่อมปุ่มกดบน GoldenGate Touch Bar กลับมาที่ FanController ---
        GoldenGateController.shared.onRequestToggleMode = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.mode == .automatic {
                    self.setCoolingPreset(.builtIn(.balanced))
                } else {
                    self.setAutomatic()
                }
            }
        }
        // -----------------------------------------------------------------
    }

    func refreshDisplayPreferences() {
        objectWillChange.send()
        if isAvailable, let thermal = temperatureHistory.last {
            publishWidgetSnapshot(thermal: thermal)
        } else if !isAvailable {
            publishUnavailableWidgetSnapshot()
        }
    }

    func handleSystemPowerEvent(_ event: SystemPowerEvent) {
        if case .willSleep = event {
            resetMemoryPressureMonitorForSleep()
        }
        let effect = sleepCoordinator.handle(
            event,
            automaticRestoreDeadline: automaticRestoreDeadline,
            now: systemPowerRuntime.now()
        )
        if effect.cancelReapply {
            reapplyTask?.cancel()
            reapplyTask = nil
        }
        if effect.clearPendingCurveApply {
            pendingCurveHardwareApply = false
        }
        if effect.pauseRestoreTimer {
            pauseAutomaticRestoreTasks()
        }
        if let remaining = effect.resumeRestoreInterval {
            resumeAutomaticRestore(remaining: remaining)
        }
        if effect.restartLockoutRetrier {
            smcLockoutRetrier.restartAfterWake()
        }
        if effect.scheduleReapply {
            scheduleReapplyCurrentMode(after: systemPowerRuntime.reapplyDelay)
        }
    }

    private func pauseAutomaticRestoreTasks() {
        automaticRestoreTask?.cancel()
        automaticRestoreTask = nil
        automaticRestoreWarningTask?.cancel()
        automaticRestoreWarningTask = nil
    }

    private func resumeAutomaticRestore(remaining: TimeInterval) {
        guard mode != .automatic, automaticRestoreDuration != .never else { return }
        scheduleAutomaticRestore(interval: remaining)
    }

    private func completeControlSwitch(resetsAutomaticRestore: Bool) {
        let resumeInterval = sleepCoordinator.noteExplicitControlSwitchSucceeded(
            resetsAutomaticRestore: resetsAutomaticRestore
        )
        if resetsAutomaticRestore {
            scheduleAutomaticRestore()
        } else if let resumeInterval {
            resumeAutomaticRestore(remaining: resumeInterval)
        }
    }

    private func completeAutomaticRestoreSwitch(trigger: RestoreTrigger) {
        guard trigger == .user else { return }
        _ = sleepCoordinator.noteExplicitControlSwitchSucceeded(resetsAutomaticRestore: true)
    }

    private func scheduleReapplyCurrentMode(after delay: TimeInterval) {
        reapplyTask?.cancel()
        let retryDelay = systemPowerRuntime.reapplyDelay
        reapplyTask = Task { @MainActor [weak self] in
            for attempt in 0..<3 {
                let wait = attempt == 0 ? delay : retryDelay
                do {
                    try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, !self.isPausedForSleep else { return }
                guard self.isBusy || self.curveUpdateTask != nil else {
                    self.reapplyCurrentMode()
                    return
                }
            }
        }
    }

    private func reapplyCurrentMode() {
        switch mode {
        case .automatic:
            break
        case .temperatureCurve:
            if let reading = latestThermalReading() {
                updateTemperatureCurve(using: reading, force: true)
            }
        case .fixed(let rpm):
            applyFixedRPM(rpm, resetsAutomaticRestore: false)
        }
    }

    private static let settledServiceStatusInterval: TimeInterval = 30
    private var lastServiceStatusRefresh = Date.distantPast

    func refreshServiceStatus() {
        refreshHelperStatus()
        refreshLaunchAtLoginStatus()
        lastServiceStatusRefresh = Date()
    }

    func setTopAppsSampling(_ enabled: Bool) {
        guard enabled != isSamplingTopApps else { return }
        isSamplingTopApps = enabled
        topAppsGeneration += 1
        topApps = nil
        let reader = topAppsReader
        topAppsQueue.async {
            reader.reset()
            if enabled { _ = reader.sample() }
        }
        if enabled { sampleTopApps(after: 0.5) }
    }

    private func sampleTopApps(after delay: TimeInterval = 0) {
        let reader = topAppsReader
        let generation = topAppsGeneration
        topAppsQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let snapshot = reader.sample() else { return }
            Task { @MainActor in
                guard let self, self.isSamplingTopApps, self.topAppsGeneration == generation else { return }
                self.topApps = snapshot
            }
        }
    }

    private func refreshUsage() {
        usage = readUsage()
        evaluateMemoryPressure(using: usage)
        Self.appendUsage(usage.cpuFraction, to: &cpuHistory)
        Self.appendUsage(usage.memoryFraction, to: &memoryHistory)
        Self.appendUsage(usage.gpuFraction, to: &gpuHistory)
        if isSamplingTopApps {
            sampleTopApps()
        }
    }

    func refresh() {
        let isSettled = helperState == .enabled && !launchAtLoginRequiresApproval
        if !isSettled
            || Date().timeIntervalSince(lastServiceStatusRefresh) >= Self.settledServiceStatusInterval {
            refreshServiceStatus()
        }
        refreshUsage()
        if localClient == nil {
            do {
                localClient = try makeReadingSource()
            } catch {
                menuBarThermalResources.record(thermal: nil, fans: [])
                recordDiagnosticSample(error: error)
                compatibilityObservation = CompatibilityObservation(
                    sampledAt: Date(), thermal: nil, fanCount: nil, connectionFailed: true
                )
                isAvailable = false
                messageText = LocalizedControlText { error.localizedDescription }
                return
            }
        }
        guard let localClient else { return }
        let thermal = localClient.thermalReading()
        appendTemperature(thermal)
        do {
            fans = try localClient.fans()
            menuBarThermalResources.record(thermal: thermal, fans: fans)
            temperatureLog.record(thermal: thermal, fans: fans, mode: mode)
            recordDiagnosticSample(thermal: thermal, fanCount: fans.count)
            compatibilityObservation = CompatibilityObservation(
                sampledAt: thermal.sampledAt, thermal: thermal, fanCount: fans.count, connectionFailed: false
            )
            helperClient.setExpectedFanCount(fans.count)
            evaluateThermalAlerts(using: thermal)
            publishWidgetSnapshot(thermal: thermal)

            // --- ส่งข้อมูลจริงเข้า GoldenGate Touch Bar ---
            let goldenGateMetrics = GoldenGateMetrics(
                cpuTemp: thermal.cpuCelsius,
                fanRPM: fans.first?.currentRPM,
                powerWatts: nil,
                modeName: "\(mode)"
            )
            GoldenGateController.shared.update(metrics: goldenGateMetrics)
            // --------------------------------------------

            if mode == .temperatureCurve, !isPausedForSleep {
                updateTemperatureCurve(using: thermal)
            }
            isAvailable = true
            if mode == .automatic {
                messageText = LocalizedControlText { fanBarText("由 macOS 自动管理", "Managed automatically by macOS") }
            }
            applyStartupPresetIfNeeded()
        } catch {
            menuBarThermalResources.record(thermal: thermal, fans: [])
            temperatureLog.record(thermal: thermal, fans: [], mode: mode)
            recordDiagnosticSample(thermal: thermal, error: error)
            compatibilityObservation = CompatibilityObservation(
                sampledAt: thermal.sampledAt, thermal: thermal, fanCount: nil, connectionFailed: false
            )
            self.localClient = nil
            isAvailable = false
            publishUnavailableWidgetSnapshot()
            messageText = LocalizedControlText { error.localizedDescription }
        }
    }

    func detectCompatibility() {
        do {
            if localClient == nil { localClient = try makeReadingSource() }
            guard let source = localClient else { return }
            let thermal = source.thermalReading()
            let count = try? source.fans().count
            compatibilityObservation = CompatibilityObservation(
                sampledAt: thermal.sampledAt, thermal: thermal, fanCount: count, connectionFailed: false
            )
            if count == nil { localClient = nil }
        } catch {
            compatibilityObservation = CompatibilityObservation(
                sampledAt: Date(), thermal: nil, fanCount: nil, connectionFailed: true
            )
        }
    }

    private func recordDiagnosticSample(thermal: ThermalReading? = nil, fanCount: Int? = nil, error: Error? = nil) {
        let code: Int32?
        if let smcError = error as? SMCError {
            switch smcError {
            case .unavailable(let value), .unsupportedKey(_, let value), .writeFailed(_, let value): code = value
            }
        } else {
            code = error == nil ? nil : -1
        }
        diagnosticSamples.append(DiagnosticSample(sampledAt: Date(), thermal: thermal,
            fanCount: fanCount, errorCode: code,
            stage: thermal == nil ? "connect" : fanCount == nil ? "fanRead" : "sample"))
        diagnosticSamples = Array(diagnosticSamples.suffix(30))
    }

    func collectDiagnosticReport() async -> DiagnosticReport {
        let state: String
        switch helperState {
        case .enabled: state = "enabled"
        case .requiresApproval: state = "requiresApproval"
        case .notRegistered: state = "notRegistered"
        case .unavailable: state = "unavailable"
        }
        var report = DiagnosticReport(diagnosticID: UUID().uuidString.lowercased(),
            capturedAt: ISO8601DateFormatter().string(from: Date()), device: compatibilityDevice,
            helperState: state, probes: [])
        report.helperStateSource = "runtime"
        report.runtimeContext = DiagnosticRuntimeContext.current()
        report.recentSamples = diagnosticSamples.filter { Date().timeIntervalSince($0.sampledAt) <= 60 }
        let makeSource = makeDiagnosticSource
        async let backgroundEvidence = Task.detached(priority: .userInitiated) {
            DiagnosticBackgroundEvidence.collect(makeSource: makeSource)
        }.value
        report.runningHelper = await Self.runningHelper(state: helperState, query: queryRunningHelperBuild)
        let evidence = await backgroundEvidence
        report.runtimeEvents = RuntimeDiagnostics.shared.snapshot() + evidence.helperEvents
        report.helperLogAvailable = evidence.helperLogAvailable
        report.crashes = evidence.crashes
        report.crashLogAvailable = evidence.crashLogAvailable
        report.thermal = evidence.thermal
        report.fanCount = evidence.fanCount
        report.connectionErrorCode = evidence.connectionErrorCode
        report.probes = evidence.probes
        report.discovery = evidence.discovery
        return report
    }

    static func loadControlHistory(
        for device: CompatibilityDevice, store: CompatibilityControlHistoryStore, recoversFromReceipts: Bool,
        loadReceipts: () throws -> [CompatibilitySavedReceipt]
    ) -> CompatibilityControlHistory? {
        if let saved = store.load(for: device) { return saved }
        guard recoversFromReceipts, store.needsRecovery(for: device) else { return nil }
        store.markRecoveryAttempted(for: device)
        guard let receipts = try? loadReceipts(),
              let recovered = CompatibilityControlHistoryStore.recover(from: receipts, for: device) else { return nil }
        store.save(recovered)
        return recovered
    }

    static func compatibilityControlMessage(for result: CompatibilityControlTestResult) -> String {
        guard result.restored else {
            return fanBarFormat("恢复系统控制失败：%@。请点击“恢复系统控制”重试。",
                "Restoring system control failed: %@. Retry Restore System Control.",
                result.currentRestoreError ?? result.currentControlError ?? "unknown")
        }
        if let error = result.currentControlError {
            return fanBarFormat("控制测试失败：%@。已恢复系统自动控制。",
                "Control test failed: %@. System automatic control restored.", error)
        }
        if result.cancelled {
            return fanBarText("控制测试已取消，已恢复系统自动控制。", "Control test cancelled. System automatic control restored.")
        }
        return fanBarText("控制测试结束，已恢复系统自动控制。请查看各项结果。",
            "Control test finished; system automatic control restored. Review the results below.")
    }

    static func runningHelper(
        state: HelperState, query: @Sendable () async -> HelperBuildQuery
    ) async -> DiagnosticRunningHelper {
        DiagnosticRunningHelper(state == .enabled ? await query() : nil)
    }

    private func persistCompatibilityControlEvidence() {
        guard !isLoadingControlHistory, !isTestingCompatibilityControl, let compatibilityHistoryStore else { return }
        let record = CompatibilityControlHistory(device: compatibilityDevice, manual: manualControlEvidence,
            curve: curveControlEvidence, manualFailure: manualControlFailure, curveFailure: curveControlFailure,
            recordedAt: Date())
        compatibilityHistoryStore.save(record)
        controlEvidenceRecordedAt = record.recordedAt
    }

    func testCompatibilityControl() {
        guard !isBusy, helperState == .enabled, mode == .automatic else { return }
        smcLockoutRetrier.cancel()
        startupPresetCoordinator.cancel()
        isBusy = true
        isTestingCompatibilityControl = true
        compatibilityControlText = LocalizedControlText { fanBarText("正在测试控制能力并恢复系统控制…", "Testing control and restoring system control…") }
        compatibilityControlTask = Task {
            await finishPendingCurveUpdate()
            let fraction = latestThermalReading().flatMap { reading in
                controlTemperature(from: reading, profile: curveProfile).map { curveProfile.fraction(at: $0) }
            }
            let result = await CompatibilityControlTest.run(client: helperClient, curveFraction: fraction)
            compatibilityControlNeedsRestore = !result.restored
            if !Task.isCancelled {
                if result.manual != .unverified {
                    manualControlFailure = result.manualFailure
                    manualControlEvidence = result.manual
                }
                if result.curve != .unverified {
                    curveControlFailure = result.curveFailure
                    curveControlEvidence = result.curve
                }
            }
            compatibilityControlText = LocalizedControlText { Self.compatibilityControlMessage(for: result) }
            isTestingCompatibilityControl = false
            if !Task.isCancelled, result.manual != .unverified || result.curve != .unverified {
                persistCompatibilityControlEvidence()
            }
            isBusy = false
            compatibilityControlTask = nil
            detectCompatibility()
        }
    }

    func cancelCompatibilityControlTest() {
        compatibilityControlTask?.cancel()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try loginItemService.register()
            } else {
                try loginItemService.unregister()
            }
            refreshLaunchAtLoginStatus()
            if launchAtLoginRequiresApproval {
                messageText = LocalizedControlText { fanBarText("请在“登录项与扩展”中允许 FanBar", "Allow FanBar in Login Items & Extensions") }
            }
        } catch {
            refreshLaunchAtLoginStatus()
            messageText = LocalizedControlText {
                fanBarFormat("无法更新登录项：%@", "Unable to update login item: %@", error.localizedDescription)
            }
        }
    }

    func openLoginItemSettings() {
        FanBarServiceManager.openLoginItemsSettings()
    }

    func enableHelper() {
        do {
            try helperService.register()
            refreshHelperStatus()
            if helperState == .requiresApproval {
                messageText = LocalizedControlText { fanBarText("请在“登录项与扩展”中允许 FanBar", "Allow FanBar in Login Items & Extensions") }
                helperService.openSettings()
            } else {
                messageText = LocalizedControlText { [state = helperState] in state.title }
            }
        } catch {
            refreshHelperStatus()
            messageText = LocalizedControlText {
                fanBarFormat("无法注册控制服务：%@", "Unable to register control service: %@", error.localizedDescription)
            }
            if helperState == .requiresApproval {
                helperService.openSettings()
            }
        }
    }

    func openHelperSettings() {
        helperService.openSettings()
    }

    static let fixedRPMPresets = [2500, 3500, 4500, 5500]

    var fixedRPMRange: ClosedRange<Int>? {
        guard let lower = fans.map(\.minimumRPM).max(),
              let upper = fans.map(\.maximumRPM).min(),
              lower > 0, lower <= upper else { return nil }
        return lower...upper
    }

    func setFixedRPM(_ rpm: Int) {
        startupPresetCoordinator.cancel()
        controlNotice = nil
        applyFixedRPM(rpm, resetsAutomaticRestore: true)
    }

    func setCustomFixedRPM(_ rpm: Int) {
        guard let range = fixedRPMRange, range.contains(rpm) else {
            let failure = LocalizedControlText { fanBarText("转速超出风扇支持的范围", "That RPM is outside the fans' supported range") }
            messageText = failure
            let title = fixedRPMRange.map { range in
                LocalizedControlText {
                    fanBarFormat(
                        "转速需在 %@–%@ RPM 之间",
                        "Choose %@–%@ RPM",
                        FanBarNumberFormatter.grouped(range.lowerBound),
                        FanBarNumberFormatter.grouped(range.upperBound)
                    )
                }
            }
            modeActionFeedback = ModeActionFeedback(
                kind: .failure,
                localizedMessage: failure,
                title: title,
                safety: LocalizedControlText { fanBarText("风扇保持原转速", "Fans keep their current speed") }
            )
            return
        }
        setFixedRPM(rpm)
    }

    private func applyFixedRPM(_ rpm: Int, resetsAutomaticRestore: Bool) {
        guard helperState == .enabled, !isBusy else {
            rejectSwitchBeforeRequest()
            return
        }
        isBusy = true
        if resetsAutomaticRestore { switchFeedback = .began }
        let progress = LocalizedControlText { fanBarFormat("正在切换到 %d RPM…", "Switching to %d RPM…", rpm) }
        messageText = progress
        beginModeAction(progress)
        Task {
            do {
                await finishPendingCurveUpdate()
                let rememberedRPM = try await FixedRPMPreference.apply(rpm, to: fixedRPMDefaults) { target in
                    try await helperClient.setAllFans(rpm: target)
                }
                manualControlFailure = nil
                manualControlEvidence = .requestSucceeded
                mode = .fixed(rpm)
                customFixedRPM = rememberedRPM
                clearTemperatureCurveState()
                completeControlSwitch(resetsAutomaticRestore: resetsAutomaticRestore)
                messageText = LocalizedControlText { fanBarFormat("固定目标：%d RPM", "Fixed target: %d RPM", rpm) }
                if let readings = try? await helperClient.fans() {
                    fans = readings
                }
                clearModeActionFeedback()
                if resetsAutomaticRestore { switchFeedback = .ended(successfully: true) }
            } catch {
                manualControlFailure = CompatibilityControlFailure(error: error)
                manualControlEvidence = .requestFailed
                let failure = LocalizedControlText {
                    fanBarFormat("控制失败：%@", "Control failed: %@", error.localizedDescription)
                }
                messageText = failure
                failSwitch(
                    error: error,
                    message: failure,
                    title: LocalizedControlText {
                        fanBarText("风扇没有响应，固定转速未生效", "The fans didn't respond; the fixed speed didn't apply")
                    },
                    retry: .fixed(rpm)
                )
                if resetsAutomaticRestore { switchFeedback = .ended(successfully: false) }
            }
            isBusy = false
        }
    }

    func setCoolingPreset(_ preset: CoolingPresetID) {
        controlNotice = nil
        selectCoolingCurvePreset(preset, enableControl: true, resetsAutomaticRestore: true)
    }

    func setAutomatic() {
        startupPresetCoordinator.cancel()
        controlNotice = nil
        if let restoreOverride = startupPresetRuntime.restoreAutomatic {
            completeAutomaticRestoreSwitch(trigger: .user)
            restoreOverride()
            return
        }
        restoreAutomatic(trigger: .user)
    }

    func setStartupCoolingPreset(_ preset: CoolingPresetID?) {
        let validated = preset.flatMap { presetExists($0) ? $0 : nil }
        startupCoolingPreset = validated
        StartupPresetPreferences.save(validated, defaults: startupPresetDefaults)
        startupPresetCoordinator.cancelIfPending()
    }

    func beginStartupPresetApplication() {
        startupPresetCoordinator.arm(preset: startupCoolingPreset, at: startupPresetRuntime.now())
        applyStartupPresetIfNeeded()
    }

    private func applyStartupPresetIfNeeded() {
        guard !isPausedForSleep, let preset = startupPresetCoordinator.pendingPreset else { return }
        guard presetExists(preset) else {
            startupPresetCoordinator.cancel()
            return
        }
        let profile = curveProfile(for: preset)
        let hasUsableTemperature = compatibilityObservation?.thermal.flatMap {
            controlTemperature(from: $0, profile: profile)
        } != nil
        let readiness = StartupPresetCoordinator.Readiness(
            helperEnabled: helperState == .enabled,
            helperMigrating: isMigratingHelper,
            hasFans: !fans.isEmpty,
            hasUsableTemperature: hasUsableTemperature,
            isBusy: isBusy,
            isAutomaticMode: mode == .automatic,
            manualControlUnsupported: manualControlUnsupported
        )
        guard let target = startupPresetCoordinator.consumePresetIfReady(
            readiness,
            at: startupPresetRuntime.now()
        ) else { return }
        if let applyOverride = startupPresetRuntime.applyPreset {
            applyOverride(self, target)
        } else {
            setCoolingPreset(target)
        }
    }

    // MARK: Notices and recovery

    func dismissControlNotice() {
        if case .handBackSoon = controlNotice {
            removeDeliveredHandBackNotification(HandBackNotification.soonIdentifier)
        }
        controlNotice = nil
    }

    func turnOnAgain(_ resumable: ResumableMode, for duration: AutomaticRestoreDuration) {
        guard mode == .automatic else { return }
        removeDeliveredHandBackNotification(HandBackNotification.endedIdentifier)
        automaticRestoreDuration = duration
        switch resumable {
        case .preset(let preset): setCoolingPreset(preset)
        case .fixed(let rpm):
            controlNotice = nil
            setFixedRPM(rpm)
        }
    }

    func performRecovery(_ recovery: ModeActionFeedback.Recovery) {
        switch recovery {
        case .retry(.preset(let preset)): setCoolingPreset(preset)
        case .retry(.fixed(let rpm)): setFixedRPM(rpm)
        case .retry(.restore): setAutomatic()
        case .openHelperSettings: openHelperSettings()
        case .enableHelper: enableHelper()
        case .chooseTemperatureSource:
            clearModeActionFeedback()
            SettingsWindowPresenter.shared.show(controller: self)
        }
    }

    #if DEBUG
    func setControlStateForTesting(
        notice: ControlNotice?,
        feedback: ModeActionFeedback? = nil,
        unsupported: Bool = false
    ) {
        controlNotice = notice
        modeActionFeedback = feedback
        manualControlUnsupported = unsupported
    }
    #endif

    func setPanelVisible(_ visible: Bool) {
        isPanelVisible = visible
        if visible {
            removeDeliveredHandBackNotification(HandBackNotification.soonIdentifier)
            refreshBannerTopMemoryAppIfNeeded(force: true)
        }
    }

    func setHandBackRemindersEnabled(_ enabled: Bool) {
        handBackRemindersEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: HandBackNotification.remindersEnabledKey)
        if enabled { requestHandBackNotificationPermissionIfNeeded(force: true) }
    }

    private func requestHandBackNotificationPermissionIfNeeded(force: Bool = false) {
        guard handBackRemindersEnabled, let notificationCenter,
              force || !requestedHandBackNotificationPermission else { return }
        requestedHandBackNotificationPermission = true
        notificationCenter.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func postHandBackNotification(_ notice: ControlNotice, identifier: String) {
        guard !isPanelVisible, handBackRemindersEnabled, let notificationCenter else { return }
        let sessionDuration: AutomaticRestoreDuration
        switch notice {
        case .handBackSoon(_, let duration, _), .handedBack(_, _, let duration, _):
            sessionDuration = duration
        }
        registerNotificationCategories(sessionDuration: sessionDuration)
        let request = UNNotificationRequest(
            identifier: identifier,
            content: ControlNoticeText.notificationContent(for: notice, controller: self),
            trigger: nil
        )
        notificationCenter.add(request) { error in
            if let error {
                NSLog("FanBar hand-back notification failed: %@", error.localizedDescription)
            }
        }
    }

    private func removeDeliveredHandBackNotification(_ identifier: String) {
        notificationCenter?.removeDeliveredNotifications(withIdentifiers: [identifier])
        notificationCenter?.removePendingNotificationRequests(withIdentifiers: [identifier])
    }

    func handleNotificationResponse(action: String, request: String, topAppPath: String? = nil) {
        if request.hasPrefix(MemoryPressureAlertSettings.notificationIdentifierPrefix) {
            handleMemoryPressureNotificationResponse(action: action, topAppPath: topAppPath)
            return
        }
        guard request.hasPrefix(HandBackNotification.threadIdentifier) else { return }
        switch action {
        case HandBackNotification.keepSameAction:
            guard mode != .automatic else { return }
            setAutomaticRestoreDuration(automaticRestoreDuration)
        case HandBackNotification.keepOnAction:
            guard mode != .automatic else { return }
            setAutomaticRestoreDuration(.never)
        case HandBackNotification.turnOnAgainAction:
            guard case .handedBack(let resumable, _, let duration, _) = controlNotice else { return }
            turnOnAgain(resumable, for: duration)
        default:
            showPanel?()
        }
    }

    func setTemperatureCurveEnabled(_ enabled: Bool) {
        if enabled {
            selectCoolingCurvePreset(
                curveCoolingPreset,
                enableControl: true,
                resetsAutomaticRestore: true
            )
        } else {
            setAutomatic()
        }
    }

    func setCurveProfile(_ profile: FanCurveProfile) {
        setCurveProfile(profile, for: curveCoolingPreset)
    }

    func curveProfile(for preset: CoolingPresetID) -> FanCurveProfile {
        if preset == curveCoolingPreset {
            return curveProfile
        }
        return storedCurveProfile(for: preset)
    }

    private func storedCurveProfile(for preset: CoolingPresetID) -> FanCurveProfile {
        switch preset {
        case .builtIn(let builtIn):
            return (curvePresetSlots[builtIn] ?? builtIn.factoryCurve).sanitized()
        case .custom(let id):
            return customPresets.first { $0.id == id }?.curve
                ?? FanCoolingPreset.balanced.factoryCurve.sanitized()
        }
    }

    private func storeCurveProfile(_ profile: FanCurveProfile, for preset: CoolingPresetID) {
        switch preset {
        case .builtIn(let builtIn):
            curvePresetSlots[builtIn] = profile
        case .custom(let id):
            guard let index = customPresets.firstIndex(where: { $0.id == id }) else { return }
            customPresets[index].curve = profile
            CustomCoolingPresetStore.save(customPresets)
        }
    }

    func setCurveProfile(_ profile: FanCurveProfile, for preset: CoolingPresetID) {
        guard presetExists(preset) else { return }
        let sanitized = profile.sanitized()
        storeCurveProfile(sanitized, for: preset)
        if preset == curveCoolingPreset {
            curveProfile = sanitized
        }
        FanCurvePreferences.save(slots: curvePresetSlots, selection: curveCoolingPreset)
        if preset == curveCoolingPreset {
            scheduleCurveHardwareApply()
        }
    }

    func replaceCurveProfile(
        _ profile: FanCurveProfile,
        for preset: CoolingPresetID,
        registeringUndoWith undoManager: UndoManager?,
        actionName: String
    ) {
        guard presetExists(preset) else { return }
        let previous = curveProfile(for: preset)
        let replacement = profile.sanitized()
        guard previous != replacement else { return }

        setCurveProfile(replacement, for: preset)
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                target.replaceCurveProfile(
                    previous,
                    for: preset,
                    registeringUndoWith: undoManager,
                    actionName: actionName
                )
            }
        }
        undoManager.setActionName(actionName)
    }

    func selectCoolingCurvePreset(
        _ preset: CoolingPresetID,
        enableControl: Bool = false,
        resetsAutomaticRestore: Bool = false
    ) {
        if enableControl {
            startupPresetCoordinator.cancel()
        }
        guard presetExists(preset) else { return }
        let targetProfile = curveProfile(for: preset)
        if enableControl || mode == .temperatureCurve {
            enableTemperatureCurve(
                preset: preset,
                profile: targetProfile,
                resetsAutomaticRestore: resetsAutomaticRestore
            )
        } else {
            completeCurveActivation(
                preset: preset,
                profile: targetProfile,
                succeeded: true
            )
        }
    }

    func completeCurveActivation(
        preset: CoolingPresetID,
        profile: FanCurveProfile,
        succeeded: Bool
    ) {
        guard succeeded, preset != curveCoolingPreset, presetExists(preset) else { return }
        storeCurveProfile(curveProfile.sanitized(), for: curveCoolingPreset)
        let sanitized = profile.sanitized()
        curveCoolingPreset = preset
        curveProfile = sanitized
        storeCurveProfile(sanitized, for: preset)
        FanCurvePreferences.save(slots: curvePresetSlots, selection: preset)
    }

    func resetActiveCurvePresetToFactory(
        undoManager: UndoManager? = nil,
        actionName: String = ""
    ) {
        guard let builtIn = curveCoolingPreset.builtInPreset else { return }
        replaceCurveProfile(
            curveProfile.resettingCurveToFactory(for: builtIn),
            for: curveCoolingPreset,
            registeringUndoWith: undoManager,
            actionName: actionName
        )
    }

    // MARK: - Preset catalog

    var allPresets: [CoolingPresetSummary] {
        FanCoolingPreset.allCases.map {
            CoolingPresetSummary(id: .builtIn($0), title: $0.title, systemImage: $0.systemImage)
        } + customPresets.map {
            CoolingPresetSummary(id: .custom($0.id), title: $0.name, systemImage: $0.symbol.systemImage)
        }
    }

    func presetSummary(for preset: CoolingPresetID) -> CoolingPresetSummary {
        allPresets.first { $0.id == preset } ?? CoolingPresetSummary(
            id: .fallback,
            title: FanCoolingPreset.balanced.title,
            systemImage: FanCoolingPreset.balanced.systemImage
        )
    }

    func presetTitle(for preset: CoolingPresetID) -> String {
        presetSummary(for: preset).title
    }

    var canAddCustomPreset: Bool {
        customPresets.count < CustomPresetRules.maximumCount
    }

    private func presetExists(_ preset: CoolingPresetID) -> Bool {
        switch preset {
        case .builtIn: true
        case .custom(let id): customPresets.contains { $0.id == id }
        }
    }

    func takenPresetNames(excluding preset: CoolingPresetID? = nil) -> [String] {
        allPresets.filter { $0.id != preset }.map(\.title)
    }

    func presetNameProblem(_ name: String, excluding preset: CoolingPresetID? = nil) -> CustomPresetRules.NameProblem? {
        CustomPresetRules.problem(with: name, takenNames: takenPresetNames(excluding: preset))
    }

    @discardableResult
    func createCustomPreset(
        name: String,
        symbol: CustomPresetSymbol,
        copying source: CoolingPresetID
    ) -> CoolingPresetID? {
        guard canAddCustomPreset, presetNameProblem(name) == nil else { return nil }
        let preset = CustomCoolingPreset(
            name: CustomPresetRules.normalized(name),
            symbol: symbol,
            curve: curveProfile(for: source)
        )
        customPresets.append(preset)
        CustomCoolingPresetStore.save(customPresets)
        let id = CoolingPresetID.custom(preset.id)
        selectCoolingCurvePreset(id)
        return id
    }

    @discardableResult
    func duplicatePreset(_ source: CoolingPresetID) -> CoolingPresetID? {
        guard presetExists(source) else { return nil }
        let summary = presetSummary(for: source)
        let symbol: CustomPresetSymbol
        if case .custom(let id) = source, let custom = customPresets.first(where: { $0.id == id }) {
            symbol = custom.symbol
        } else {
            symbol = .defaultSymbol
        }
        return createCustomPreset(
            name: CustomPresetRules.copyName(of: summary.title, takenNames: takenPresetNames()),
            symbol: symbol,
            copying: source
        )
    }

    @discardableResult
    func renameCustomPreset(_ preset: CoolingPresetID, to name: String) -> CustomPresetRules.NameProblem? {
        guard case .custom(let id) = preset,
              let index = customPresets.firstIndex(where: { $0.id == id }) else { return nil }
        if let problem = presetNameProblem(name, excluding: preset) { return problem }
        customPresets[index].name = CustomPresetRules.normalized(name)
        CustomCoolingPresetStore.save(customPresets)
        if preset == curveCoolingPreset, mode == .temperatureCurve { updateCurveMessage() }
        return nil
    }

    func setCustomPresetSymbol(_ preset: CoolingPresetID, symbol: CustomPresetSymbol) {
        guard case .custom(let id) = preset,
              let index = customPresets.firstIndex(where: { $0.id == id }) else { return }
        customPresets[index].symbol = symbol
        CustomCoolingPresetStore.save(customPresets)
    }

    func deleteCustomPreset(_ preset: CoolingPresetID) {
        guard case .custom(let id) = preset,
              let index = customPresets.firstIndex(where: { $0.id == id }) else { return }
        CoolingPresetPreferences.removing(preset)
        StartupPresetPreferences.removing(preset, defaults: startupPresetDefaults)
        if startupCoolingPreset == preset {
            startupCoolingPreset = nil
        }
        startupPresetCoordinator.cancelIfPending(matching: preset)
        if preset == curveCoolingPreset {
            let replacement: CoolingPresetID
            if mode == .temperatureCurve {
                replacement = .fallback
            } else {
                let ids = allPresets.map(\.id)
                let position = ids.firstIndex(of: preset) ?? 0
                replacement = ids[max(position - 1, 0)]
            }
            curveCoolingPreset = replacement
            curveProfile = storedCurveProfile(for: replacement)
        }
        customPresets.remove(at: index)
        CustomCoolingPresetStore.save(customPresets)
        FanCurvePreferences.save(slots: curvePresetSlots, selection: curveCoolingPreset)
        if mode == .temperatureCurve {
            updateCurveMessage()
            scheduleCurveHardwareApply()
        }
    }

    func setCurveHysteresisCelsius(_ value: Double) {
        var next = curveProfile
        next.hysteresisCelsius = value
        setCurveProfile(next)
    }

    func setCurveMaxFractionStep(_ value: Float) {
        var next = curveProfile
        next.maxFractionStepPerUpdate = value
        setCurveProfile(next)
    }

    private func scheduleCurveHardwareApply() {
        guard mode == .temperatureCurve, !isBusy, !isPausedForSleep else { return }
        if curveUpdateTask != nil {
            pendingCurveHardwareApply = true
            return
        }
        if let reading = latestThermalReading() {
            updateTemperatureCurve(using: reading, force: true)
        }
    }

    func setCurveSensor(_ sensor: FanCurveSensor) {
        var next = curveProfile
        next.sensor = sensor
        setCurveProfile(next)
    }

    func updateCurvePoint(id: UUID, celsius: Double? = nil, fraction: Float? = nil) {
        var next = curveProfile
        guard let index = next.points.firstIndex(where: { $0.id == id }) else { return }
        if let celsius { next.points[index].celsius = celsius }
        if let fraction { next.points[index].fraction = fraction }
        setCurveProfile(next)
    }

    @discardableResult
    func insertCurvePoint(after id: UUID) -> UUID? {
        guard let next = curveProfile.insertingPoint(after: id) else { return nil }
        let existing = Set(curveProfile.points.map(\.id))
        setCurveProfile(next)
        return next.points.first { !existing.contains($0.id) }?.id
    }

    func removeCurvePoint(id: UUID) {
        var next = curveProfile
        guard next.points.count > FanCurveProfile.minimumPointCount else { return }
        next.points.removeAll { $0.id == id }
        setCurveProfile(next)
    }

    func setHighTemperatureThreshold(_ celsius: Double) {
        let threshold = ThermalAlertSettings.clampedThreshold(celsius)
        guard threshold != highTemperatureThresholdCelsius else { return }
        highTemperatureThresholdCelsius = threshold
        UserDefaults.standard.set(threshold, forKey: ThermalAlertSettings.thresholdKey)
        thermalAlertMonitor.thresholdCelsius = threshold
        if let latest = latestThermalReading() {
            evaluateThermalAlerts(using: latest)
        }
    }

    func setHighTemperatureAlertSound(_ sound: ThermalAlertSound) {
        highTemperatureAlertSound = sound
        if let storedValue = sound.storedValue {
            UserDefaults.standard.set(storedValue, forKey: ThermalAlertSettings.soundKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ThermalAlertSettings.soundKey)
        }
        previewHighTemperatureAlertSound()
    }

    func previewHighTemperatureAlertSound() {
        if let name = highTemperatureAlertSound.systemSoundName {
            ThermalAlertSoundPlayer.play(name)
        }
    }

    func setUsage(_ latest: SystemUsage) {
        usage = latest
    }

    func setNotificationPermissionDeniedMessage() {
        messageText = LocalizedControlText {
            fanBarText(
                "未获得通知权限，请在系统设置中允许 FanBar 发送通知",
                "Notification permission was not granted. Allow FanBar notifications in System Settings."
            )
        }
    }

    func setHighTemperatureNotificationsEnabled(_ enabled: Bool) {
        highTemperatureNotificationRequestID += 1
        let requestID = highTemperatureNotificationRequestID

        guard enabled else {
            highTemperatureNotificationsEnabled = false
            isRequestingHighTemperatureNotificationPermission = false
            thermalAlertMonitor.reset()
            UserDefaults.standard.set(
                false,
                forKey: ThermalAlertSettings.notificationsEnabledKey
            )
            return
        }

        isRequestingHighTemperatureNotificationPermission = true
        guard let notificationCenter else {
            isRequestingHighTemperatureNotificationPermission = false
            highTemperatureNotificationsEnabled = false
            return
        }
        notificationCenter.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            Task { @MainActor [weak self] in
                guard let self, requestID == self.highTemperatureNotificationRequestID else { return }
                self.isRequestingHighTemperatureNotificationPermission = false

                guard granted else {
                    self.highTemperatureNotificationsEnabled = false
                    UserDefaults.standard.set(
                        false,
                        forKey: ThermalAlertSettings.notificationsEnabledKey
                    )
                    self.setNotificationPermissionDeniedMessage()
                    return
                }

                self.highTemperatureNotificationsEnabled = true
                self.thermalAlertMonitor.reset()
                self.thermalAlertSoundGate.reset()
                UserDefaults.standard.set(
                    true,
                    forKey: ThermalAlertSettings.notificationsEnabledKey
                )
                if let latest = self.latestThermalReading() {
                    self.evaluateThermalAlerts(using: latest)
                }
            }
        }
    }

    private func enableTemperatureCurve(
        preset: CoolingPresetID,
        profile: FanCurveProfile,
        resetsAutomaticRestore: Bool = true
    ) {
        guard helperState == .enabled, !isBusy else {
            rejectSwitchBeforeRequest()
            return
        }
        guard let reading = latestThermalReading(),
              let temperature = controlTemperature(from: reading, profile: profile) else {
            failMissingTemperature(for: preset, profile: profile)
            return
        }

        let fraction = profile.fraction(at: temperature)
        isBusy = true
        if resetsAutomaticRestore { switchFeedback = .began }
        let progress = LocalizedControlText { [weak self = self] in
            guard let self else { return "" }
            return fanBarFormat("正在切换到%@温控…", "Switching to %@ curve…", self.presetTitle(for: preset))
        }
        messageText = progress
        beginModeAction(progress)
        Task {
            do {
                await finishPendingCurveUpdate()
                try await helperClient.setCoolingFraction(fraction)
                curveControlFailure = nil
                curveControlEvidence = .requestSucceeded
                completeCurveActivation(
                    preset: preset,
                    profile: profile,
                    succeeded: true
                )
                mode = .temperatureCurve
                curveTemperatureCelsius = temperature
                curveOutputFraction = fraction
                completeControlSwitch(resetsAutomaticRestore: resetsAutomaticRestore)
                updateCurveMessage()
                if let readings = try? await helperClient.fans() {
                    fans = readings
                }
                clearModeActionFeedback()
                if resetsAutomaticRestore { switchFeedback = .ended(successfully: true) }
            } catch {
                curveControlFailure = CompatibilityControlFailure(error: error)
                curveControlEvidence = .requestFailed
                clearTemperatureCurveState()
                failCurveActivation(error: error, preset: preset)
                if resetsAutomaticRestore { switchFeedback = .ended(successfully: false) }
            }
            isBusy = false
        }
    }

    private func updateTemperatureCurve(using reading: ThermalReading, force: Bool = false) {
        guard mode == .temperatureCurve,
              !isBusy,
              !isPausedForSleep,
              curveUpdateTask == nil else { return }
        guard let temperature = controlTemperature(from: reading) else {
            curveMissingTemperatureSamples += 1
            if curveMissingTemperatureSamples >= 15 {
                messageText = LocalizedControlText {
                    fanBarText("温度传感器不可用，正在恢复系统控制…", "Temperature sensor unavailable; restoring system control…")
                }
                restoreAutomatic(trigger: .missingTemperature(curveProfile.sensor))
            }
            return
        }
        curveMissingTemperatureSamples = 0

        let fraction = targetCurveFraction(for: temperature, force: force)
        curveTemperatureCelsius = temperature
        guard FanCurveControlTarget.shouldApply(
            targetFraction: fraction,
            previousFraction: curveOutputFraction,
            profile: curveProfile,
            force: force
        ) else {
            updateCurveMessage()
            return
        }

        curveUpdateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.curveUpdateTask = nil
                if self.pendingCurveHardwareApply {
                    self.pendingCurveHardwareApply = false
                    self.scheduleCurveHardwareApply()
                }
            }
            do {
                try await self.helperClient.setCoolingFraction(fraction)
                guard self.mode == .temperatureCurve else { return }
                self.curveLockoutBreaker.reset()
                self.curveOutputFraction = fraction
                self.updateCurveMessage()
            } catch {
                guard self.mode == .temperatureCurve else { return }
                self.curveOutputFraction = nil
                if self.curveLockoutBreaker.recordFailure(error) {
                    self.stopControlForSMCLockout()
                    return
                }
                self.messageText = LocalizedControlText {
                    fanBarFormat("智能温控更新失败：%@", "Smart cooling update failed: %@", error.localizedDescription)
                }
            }
        }
    }

    private func targetCurveFraction(for temperature: Double, force: Bool) -> Float {
        FanCurveControlTarget.fraction(
            profile: curveProfile,
            temperature: temperature,
            previousFraction: curveOutputFraction,
            force: force
        )
    }

    private func controlTemperature(
        from reading: ThermalReading,
        profile: FanCurveProfile? = nil
    ) -> Double? {
        (profile ?? curveProfile).sensor.temperature(in: reading)
    }

    private func evaluateThermalAlerts(using reading: ThermalReading) {
        guard highTemperatureNotificationsEnabled,
              !isRequestingHighTemperatureNotificationPermission else {
            thermalAlertMonitor.reset()
            return
        }

        let alerts = thermalAlertMonitor.alerts(for: reading)
        guard !alerts.isEmpty else { return }

        let content = UNMutableNotificationContent()
        content.title = fanBarText("FanBar 高温预警", "FanBar High Temperature Warning")
        content.body = ThermalAlertFormatting.notificationBody(
            alerts: alerts,
            thresholdCelsius: highTemperatureThresholdCelsius
        )
        let sound = highTemperatureAlertSound
        if sound != .silent, thermalAlertSoundGate.allowsSound(at: Date()) {
            content.sound = sound.deliver(playing: ThermalAlertSoundPlayer.play)
        }

        let request = UNNotificationRequest(
            identifier: "\(ThermalAlertSettings.notificationIdentifierPrefix).\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        notificationCenter?.add(request) { error in
            if let error {
                NSLog("FanBar high-temperature notification failed: %@", error.localizedDescription)
            }
        }
    }

    private func latestThermalReading() -> ThermalReading? {
        if let latest = temperatureHistory.last { return latest }
        return localClient?.thermalReading()
    }

    private func updateCurveMessage() {
        guard let temperature = curveTemperatureCelsius,
              let fraction = curveOutputFraction else { return }
        messageText = LocalizedControlText { [weak self = self] in
            guard let self else { return "" }
            return FanCurveDisplayFormatting.curveStatusMessage(
                presetTitle: self.presetTitle(for: curveCoolingPreset),
                temperatureCelsius: temperature,
                fraction: fraction
            )
        }
    }

    private func finishPendingCurveUpdate() async {
        let pending = curveUpdateTask
        pending?.cancel()
        await pending?.value
        curveUpdateTask = nil
        await smcLockoutRetrier.finishInFlightWrite()
        await handBackTask?.value
    }

    private func clearTemperatureCurveState() {
        curveTemperatureCelsius = nil
        curveOutputFraction = nil
        curveMissingTemperatureSamples = 0
        curveLockoutBreaker.reset()
    }

    private func stopControlForSMCLockout() {
        let resumable = currentResumableMode
        let sessionDuration = automaticRestoreDuration
        mode = .automatic
        clearTemperatureCurveState()
        clearAutomaticRestore()
        messageText = LocalizedControlText {
            fanBarText("SMC 暂时拒绝风扇写入，FanBar 会自动重试", "The SMC is refusing fan writes for now; FanBar will keep retrying")
        }
        announceHandBack(of: resumable, trigger: .smcRejectingWrites, duration: sessionDuration)
        handBackInBackground()
        guard let resumable else { return }
        smcLockoutRetrier.start(resumable, duration: sessionDuration)
    }

    var canAttemptSMCLockoutRecovery: Bool {
        mode == .automatic
            && helperState == .enabled
            && !isBusy
            && curveUpdateTask == nil
            && !isPausedForSleep
    }

    private func makeSMCLockoutRetrier() -> SMCLockoutRetrier {
        let retrier = SMCLockoutRetrier()
        retrier.isReady = { [weak self] in
            self?.canAttemptSMCLockoutRecovery ?? false
        }
        retrier.resolveWrite = { [weak self] in self?.smcLockoutRecoveryWrite(for: $0) }
        retrier.perform = { [weak self, helperClient] write in
            await self?.handBackTask?.value
            switch write {
            case .fixedRPM(let rpm): try await helperClient.setAllFans(rpm: rpm)
            case .coolingFraction(let fraction): try await helperClient.setCoolingFraction(fraction)
            }
        }
        retrier.onRecovered = { [weak self] in self?.resumeAfterSMCLockout($0) }
        retrier.onGaveUp = { [weak self] reason in
            self?.messageText = reason.message
        }
        return retrier
    }

    private func resumeAfterSMCLockout(_ recovery: SMCLockoutRecovery) {
        guard mode == .automatic else { return }
        turnOnAgain(recovery.mode, for: recovery.duration)
        guard !isBusy else { return }
        handBackInBackground()
    }

    private func handBackInBackground() {
        let previous = handBackTask
        handBackTask = Task { [helperClient] in
            await previous?.value
            try? await helperClient.restoreAutomatic()
        }
    }

    private func smcLockoutRecoveryWrite(for resumable: ResumableMode) -> SMCLockoutRecovery.Write? {
        var profile: FanCurveProfile?
        if case .preset(let preset) = resumable, presetExists(preset) {
            profile = curveProfile(for: preset)
        }
        return SMCLockoutRecovery.write(for: resumable, profile: profile, reading: latestThermalReading())
    }

    func setDefaultAutomaticRestoreDuration(_ duration: AutomaticRestoreDuration) {
        defaultAutomaticRestoreDuration = duration
        UserDefaults.standard.set(duration.rawValue, forKey: automaticRestorePreferenceKey)
        setAutomaticRestoreDuration(duration)
    }

    func setAutomaticRestoreDuration(_ duration: AutomaticRestoreDuration) {
        automaticRestoreDuration = duration
        if mode != .automatic {
            scheduleAutomaticRestore()
        }
    }

    enum RestoreTrigger: Equatable {
        case user
        case timer
        case missingTemperature(FanCurveSensor)
        case smcRejectingWrites

        var handBackReason: HandBackReason? {
            switch self {
            case .user: nil
            case .timer: .timer
            case .missingTemperature(let sensor): .missingTemperature(sensor)
            case .smcRejectingWrites: .smcRejectingWrites
            }
        }
    }

    private var currentResumableMode: ResumableMode? {
        switch mode {
        case .automatic: nil
        case .temperatureCurve: .preset(curveCoolingPreset)
        case .fixed(let rpm): .fixed(rpm)
        }
    }

    // swiftlint:disable:next function_body_length
    private func restoreAutomatic(trigger: RestoreTrigger) {
        let triggeredByTimer = trigger == .timer
        guard !isBusy else {
            if triggeredByTimer {
                scheduleAutomaticRestoreRetry(after: 1)
            }
            return
        }
        let resumable = currentResumableMode
        let sessionDuration = automaticRestoreDuration
        guard helperState == .enabled else {
            mode = .automatic
            clearTemperatureCurveState()
            clearAutomaticRestore()
            completeAutomaticRestoreSwitch(trigger: trigger)
            messageText = LocalizedControlText { [state = helperState] in state.title }
            announceHandBack(of: resumable, trigger: trigger, duration: sessionDuration)
            return
        }
        isBusy = true
        switchFeedback = .began
        let progress = LocalizedControlText { fanBarText("正在恢复系统控制…", "Restoring system control…") }
        messageText = progress
        beginModeAction(progress)
        Task {
            do {
                await finishPendingCurveUpdate()
                try await helperClient.restoreAutomatic()
                mode = .automatic
                clearTemperatureCurveState()
                clearAutomaticRestore()
                completeAutomaticRestoreSwitch(trigger: trigger)
                messageText = LocalizedControlText {
                    triggeredByTimer
                        ? fanBarText("定时结束，已恢复 macOS 自动控制", "Timer ended; macOS automatic control restored")
                        : fanBarText("已恢复 macOS 自动控制", "macOS automatic control restored")
                }
                if let readings = try? await helperClient.fans() {
                    fans = readings
                }
                compatibilityControlNeedsRestore = false
                if compatibilityControlMessage != nil {
                    compatibilityControlText = LocalizedControlText { fanBarText("已恢复 macOS 自动控制", "macOS automatic control restored") }
                }
                clearModeActionFeedback()
                announceHandBack(of: resumable, trigger: trigger, duration: sessionDuration)
                switchFeedback = .ended(successfully: true)
            } catch {
                let failure = LocalizedControlText {
                    fanBarFormat("恢复失败：%@", "Restore failed: %@", error.localizedDescription)
                }
                messageText = failure
                if compatibilityControlMessage != nil { compatibilityControlText = failure }
                let isConnection = helperSettingsActionNeeded(for: error)
                modeActionFeedback = ModeActionFeedback(
                    kind: .failure,
                    localizedMessage: failure,
                    title: isConnection
                        ? Self.unreachableServiceTitle
                        : LocalizedControlText { fanBarText("没能交回 macOS", "Couldn't hand back to macOS") },
                    safety: safetyLine(),
                    isRisk: true,
                    recovery: isConnection ? .openHelperSettings : .retry(.restore),
                    detail: error.localizedDescription
                )
                switchFeedback = .ended(successfully: false)
                if triggeredByTimer {
                    scheduleAutomaticRestoreRetry(after: 5)
                }
            }
            isBusy = false
        }
    }

    private func announceHandBack(
        of resumable: ResumableMode?,
        trigger: RestoreTrigger,
        duration: AutomaticRestoreDuration
    ) {
        removeDeliveredHandBackNotification(HandBackNotification.soonIdentifier)
        guard let resumable, let reason = trigger.handBackReason else {
            controlNotice = nil
            return
        }
        let notice = ControlNotice.handedBack(mode: resumable, reason: reason, duration: duration, at: Date())
        controlNotice = notice
        postHandBackNotification(notice, identifier: HandBackNotification.endedIdentifier)
    }

    private func scheduleAutomaticRestore(interval overrideInterval: TimeInterval? = nil) {
        automaticRestoreTask?.cancel()
        cancelHandBackWarning()
        sleepCoordinator.clearSavedRestoreRemaining()
        guard mode != .automatic, automaticRestoreDuration != .never else {
            automaticRestoreDeadline = nil
            automaticRestoreTask = nil
            return
        }

        requestHandBackNotificationPermissionIfNeeded()
        let interval = overrideInterval
            ?? automaticRestoreTestInterval
            ?? TimeInterval(automaticRestoreDuration.rawValue)
        let deadline = systemPowerRuntime.now().addingTimeInterval(interval)
        automaticRestoreDeadline = deadline
        automaticRestoreTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.restoreAutomaticAfterTimer()
        }
        if let warningDelay = HandBackWarning.delay(untilDeadline: interval) {
            automaticRestoreWarningTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: UInt64(warningDelay * 1_000_000_000))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.warnBeforeHandBack(deadline: deadline)
            }
        }
    }

    private func warnBeforeHandBack(deadline: Date) {
        guard mode != .automatic, automaticRestoreDeadline == deadline,
              let resumable = currentResumableMode else { return }
        let notice = ControlNotice.handBackSoon(mode: resumable, duration: automaticRestoreDuration, deadline: deadline)
        controlNotice = notice
        postHandBackNotification(notice, identifier: HandBackNotification.soonIdentifier)
    }

    private func cancelHandBackWarning() {
        automaticRestoreWarningTask?.cancel()
        automaticRestoreWarningTask = nil
        if case .handBackSoon = controlNotice { controlNotice = nil }
        removeDeliveredHandBackNotification(HandBackNotification.soonIdentifier)
    }

    private func restoreAutomaticAfterTimer() {
        guard mode != .automatic else {
            clearAutomaticRestore()
            return
        }
        restoreAutomatic(trigger: .timer)
    }

    private func scheduleAutomaticRestoreRetry(after interval: TimeInterval) {
        automaticRestoreTask?.cancel()
        automaticRestoreTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.restoreAutomaticAfterTimer()
        }
    }

    private func clearAutomaticRestore() {
        automaticRestoreTask?.cancel()
        cancelHandBackWarning()
        sleepCoordinator.clearSavedRestoreRemaining()
        automaticRestoreTask = nil
        automaticRestoreDeadline = nil
        automaticRestoreDuration = defaultAutomaticRestoreDuration
    }

    static let unreachableServiceTitle = LocalizedControlText {
        fanBarText("连不上控制服务", "Can't reach the control service")
    }

    private func safetyLine() -> LocalizedControlText {
        switch mode {
        case .automatic:
            return LocalizedControlText { fanBarText("风扇仍由 macOS 控制", "macOS is still controlling the fans") }
        case .fixed(let rpm):
            return LocalizedControlText {
                fanBarFormat("风扇仍保持 %@ RPM", "Fans are still held at %@ RPM", FanBarNumberFormatter.grouped(rpm))
            }
        case .temperatureCurve:
            let preset = curveCoolingPreset
            return LocalizedControlText { [weak self = self] in
                guard let self else { return "" }
                return fanBarFormat("风扇仍按%@运行", "Fans still follow %@", self.presetTitle(for: preset))
            }
        }
    }

    private func failCurveActivation(error: Error, preset: CoolingPresetID) {
        let failure = LocalizedControlText { [weak self = self] in
            guard let self else { return "" }
            return fanBarFormat(
                "%@温控开启失败：%@",
                "Unable to enable %@ curve: %@",
                self.presetTitle(for: preset),
                error.localizedDescription
            )
        }
        messageText = failure
        failSwitch(
            error: error,
            message: failure,
            title: LocalizedControlText { [weak self = self] in
                guard let self else { return "" }
                return fanBarFormat(
                    "风扇没有响应，%@未开启",
                    "The fans didn't respond; %@ didn't start",
                    self.presetTitle(for: preset)
                )
            },
            retry: .preset(preset)
        )
    }

    private func failMissingTemperature(for preset: CoolingPresetID, profile: FanCurveProfile) {
        let failure = LocalizedControlText {
            fanBarFormat("未读取到可用于%@温控的温度来源", "No temperature is available for %@ curve control", profile.sensor.title)
        }
        messageText = failure
        let sensor = profile.sensor
        modeActionFeedback = ModeActionFeedback(
            kind: .failure,
            localizedMessage: failure,
            title: LocalizedControlText { [weak self = self] in
                guard let self else { return "" }
                return fanBarFormat(
                    "读不到 %@ 温度，无法开启%@",
                    "Can't read the %@ temperature, so %@ can't start",
                    sensor.shortName,
                    self.presetTitle(for: preset)
                )
            },
            safety: safetyLine(),
            recovery: .chooseTemperatureSource
        )
    }

    private func rejectSwitchBeforeRequest() {
        let failure = LocalizedControlText {
            fanBarText("请先启用并批准控制服务", "Enable and approve the control service first")
        }
        messageText = failure
        let title: LocalizedControlText
        let recovery: ModeActionFeedback.Recovery?
        if helperState == .enabled {
            title = LocalizedControlText { fanBarText("上一次切换还没完成", "The last switch hasn't finished yet") }
            recovery = nil
        } else {
            title = LocalizedControlText { fanBarText("控制服务未启用", "The control service is off") }
            switch helperState {
            case .notRegistered: recovery = .enableHelper
            case .requiresApproval: recovery = .openHelperSettings
            case .enabled, .unavailable: recovery = nil
            }
        }
        modeActionFeedback = ModeActionFeedback(
            kind: .failure,
            localizedMessage: failure,
            title: title,
            safety: safetyLine(),
            recovery: recovery
        )
    }

    private func failSwitch(
        error: Error,
        message: LocalizedControlText,
        title: LocalizedControlText,
        retry: ModeActionFeedback.RetryTarget
    ) {
        if (error as? HelperClientError)?.indicatesMissingFanModeKey == true {
            manualControlUnsupported = true
            clearModeActionFeedback()
            return
        }
        if mode == .automatic { automaticRestoreDuration = defaultAutomaticRestoreDuration }
        let isConnection = helperSettingsActionNeeded(for: error)
        modeActionFeedback = ModeActionFeedback(
            kind: .failure,
            localizedMessage: message,
            title: isConnection ? Self.unreachableServiceTitle : title,
            safety: safetyLine(),
            recovery: isConnection ? .openHelperSettings : .retry(retry),
            detail: error.localizedDescription
        )
    }

    func beginModeAction(_ message: String) {
        modeActionFeedback = ModeActionFeedback(kind: .inProgress, message: message)
    }

    func failModeAction(_ message: String, offersHelperSettings: Bool = false) {
        modeActionFeedback = ModeActionFeedback(
            kind: .failure,
            message: message,
            offersHelperSettings: offersHelperSettings
        )
    }

    private func helperSettingsActionNeeded(for error: Error) -> Bool {
        (error as? HelperClientError)?.isConnectionFailure == true
    }

    private func beginModeAction(_ message: LocalizedControlText) {
        smcLockoutRetrier.cancel()
        modeActionFeedback = ModeActionFeedback(kind: .inProgress, localizedMessage: message)
    }

    private func failModeAction(_ message: LocalizedControlText, offersHelperSettings: Bool = false) {
        modeActionFeedback = ModeActionFeedback(kind: .failure, localizedMessage: message, offersHelperSettings: offersHelperSettings)
    }

    func clearModeActionFeedback() {
        modeActionFeedback = nil
    }

    func quit() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            NSApplication.shared.terminate(nil)
        }
        Task {
            await finishPendingCurveUpdate()
            if helperState == .enabled {
                try? await helperClient.restoreAutomatic()
            }
            NSApplication.shared.terminate(nil)
        }
    }

    private func currentHelperStatus() -> FanBarServiceStatus {
        if let readHelperStatus = startupPresetRuntime.readHelperStatus {
            return readHelperStatus()
        }
        helperService.refresh()
        return helperService.status
    }

    private func refreshHelperStatus() {
        switch currentHelperStatus() {
        case .enabled:
            helperState = .enabled
            migrateHelperIfNeeded()
        case .requiresApproval:
            helperState = .requiresApproval
        case .notRegistered:
            helperState = .notRegistered
        case .unavailable:
            helperState = .unavailable
        }
    }

    private func migrateHelperIfNeeded() {
        guard !helperMigrationAttempted else { return }
        guard helperBuildVersion != "unknown" else {
            helperMigrationAttempted = true
            return
        }
        let savedVersion = UserDefaults.standard.string(forKey: helperBuildVersionPreferenceKey)
        let savedBundlePath = UserDefaults.standard.string(
            forKey: helperBundlePathPreferenceKey
        )
        guard HelperMigrationPolicy.requiresMigration(
            currentBuildVersion: helperBuildVersion,
            currentBundlePath: helperBundlePath,
            savedBuildVersion: savedVersion,
            savedBundlePath: savedBundlePath
        ) else {
            helperMigrationAttempted = true
            return
        }

        if LegacyHelperDaemon.isUsed(on: ProcessInfo.processInfo.operatingSystemVersion), savedVersion == nil {
            UserDefaults.standard.set(
                helperBuildVersion,
                forKey: helperBuildVersionPreferenceKey
            )
            UserDefaults.standard.set(
                helperBundlePath,
                forKey: helperBundlePathPreferenceKey
            )
            helperMigrationAttempted = true
            return
        }

        helperMigrationAttempted = true
        isMigratingHelper = true
        Task { @MainActor [weak self] in
            await self?.runHelperMigration()
        }
    }

    func runHelperMigration(reRegister: (@MainActor () async throws -> Void)? = nil) async {
        isMigratingHelper = true
        defer {
            isMigratingHelper = false
            applyStartupPresetIfNeeded()
        }
        do {
            if let reRegister {
                try await reRegister()
            } else {
                try await reRegisterHelper()
            }
            guard currentHelperStatus() == .enabled else {
                messageText = LocalizedControlText {
                    fanBarText("请在系统设置中批准新版控制服务", "Approve the updated control service in System Settings")
                }
                refreshHelperStatus()
                return
            }
            UserDefaults.standard.set(
                helperBuildVersion,
                forKey: helperBuildVersionPreferenceKey
            )
            UserDefaults.standard.set(
                helperBundlePath,
                forKey: helperBundlePathPreferenceKey
            )
            refreshHelperStatus()
        } catch {
            startupPresetCoordinator.cancel()
            messageText = LocalizedControlText {
                fanBarText("控制服务更新失败，请重新打开 FanBar", "Control service update failed; reopen FanBar")
            }
            refreshHelperStatus()
        }
    }

    private func reRegisterHelper() async throws {
        try await helperService.unregister()
        for attempt in 0..<3 {
            do {
                try helperService.register()
                return
            } catch {
                guard attempt < 2 else { throw error }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func refreshLaunchAtLoginStatus() {
        loginItemService.refresh()
        launchAtLoginEnabled = loginItemService.status == .enabled
        launchAtLoginRequiresApproval = loginItemService.status == .requiresApproval
    }

    private func widgetSnapshotMode(for mode: Mode) -> FanBarWidgetSnapshot.Mode {
        switch mode {
        case .automatic:
            return .automatic
        case .temperatureCurve:
            return .temperatureCurve
        case .fixed:
            return .fixed
        }
    }

    private func publishWidgetSnapshot(thermal: ThermalReading) {
        let snapshot = FanBarWidgetSnapshot(
            updatedAt: thermal.sampledAt,
            fans: fans.map {
                FanBarWidgetSnapshot.Fan(
                    index: $0.index,
                    currentRPM: $0.currentRPM,
                    minimumRPM: $0.minimumRPM,
                    maximumRPM: $0.maximumRPM,
                    isManual: $0.isManual
                )
            },
            cpuCelsius: thermal.cpuDisplayCelsius,
            mode: widgetSnapshotMode(for: mode),
            isAvailable: true,
            language: FanBarLanguage.current,
            temperatureUnit: FanBarTemperatureUnit.current
        )
        publishWidgetSnapshotIfNeeded(snapshot)
    }

    private func publishUnavailableWidgetSnapshot() {
        let snapshot = FanBarWidgetSnapshot(
            fans: fans.map {
                FanBarWidgetSnapshot.Fan(
                    index: $0.index,
                    currentRPM: $0.currentRPM,
                    minimumRPM: $0.minimumRPM,
                    maximumRPM: $0.maximumRPM,
                    isManual: $0.isManual
                )
            },
            cpuCelsius: temperatureHistory.last?.cpuDisplayCelsius,
            mode: widgetSnapshotMode(for: mode),
            isAvailable: false,
            language: FanBarLanguage.current,
            temperatureUnit: FanBarTemperatureUnit.current
        )
        publishWidgetSnapshotIfNeeded(snapshot)
    }

    private static let widgetSnapshotMinimumWriteInterval: TimeInterval = 5
    private static let widgetTimelineMinimumReloadInterval: TimeInterval = 60

    private func publishWidgetSnapshotIfNeeded(_ snapshot: FanBarWidgetSnapshot) {
        if case .disabled = widgetSnapshotDestination { return }

        let previous = lastPublishedWidgetSnapshot
        let isAvailabilityTransition = previous?.isAvailable != snapshot.isAvailable
        let isDisplayPreferenceChange = previous?.language != snapshot.language
            || previous?.temperatureUnit != snapshot.temperatureUnit
        let contentUnchanged = previous?.hasSameDisplayContent(as: snapshot) ?? false

        guard isAvailabilityTransition || isDisplayPreferenceChange || !contentUnchanged else { return }

        if !isAvailabilityTransition,
            !isDisplayPreferenceChange,
            let lastPublish = lastWidgetSnapshotPublishDate,
            Date().timeIntervalSince(lastPublish) < Self.widgetSnapshotMinimumWriteInterval {
            return
        }

        do {
            switch widgetSnapshotDestination {
            case .sharedContainer:
                try snapshot.save()
            case .directory(let containerDirectory):
                try snapshot.save(containerDirectory: containerDirectory)
            case .disabled:
                return
            }
        } catch {
            NSLog("FanBar widget snapshot save failed: %@", String(describing: error))
            return
        }
        lastPublishedWidgetSnapshot = snapshot
        lastWidgetSnapshotPublishDate = Date()
        if case .sharedContainer = widgetSnapshotDestination {
            let shouldReloadImmediately = previous == nil
                || isAvailabilityTransition
                || isDisplayPreferenceChange
                || previous?.mode != snapshot.mode
            requestWidgetTimelineReloadIfNeeded(force: shouldReloadImmediately)
        }
    }

    private func requestWidgetTimelineReloadIfNeeded(force: Bool = false) {
#if canImport(WidgetKit)
        let now = Date()
        guard force
            || lastWidgetTimelineReloadDate == nil
            || now.timeIntervalSince(lastWidgetTimelineReloadDate!)
                >= Self.widgetTimelineMinimumReloadInterval else {
            return
        }
        lastWidgetTimelineReloadDate = now
        WidgetCenter.shared.reloadTimelines(ofKind: FanBarWidgetSnapshot.kind)
#endif
    }

    private func appendTemperature(_ reading: ThermalReading) {
        guard reading.cpuCelsius != nil
            || reading.gpuCelsius != nil
            || reading.ssdCelsius != nil
            || reading.batteryCelsius != nil else { return }
        temperatureHistory.append(reading)
        let earliestSampleDate = reading.sampledAt.addingTimeInterval(-TemperatureChartTimeAxis.retainedDuration)
        temperatureHistory.removeAll { $0.sampledAt < earliestSampleDate }
        if temperatureHistory.count > maximumTemperatureSamples {
            temperatureHistory.removeFirst(temperatureHistory.count - maximumTemperatureSamples)
        }
        persistTemperatureHistoryIfNeeded()
    }

    private func persistTemperatureHistoryIfNeeded(now: Date = Date()) {
        if case .disabled = widgetSnapshotDestination { return }
        if let lastSave = lastTemperatureHistorySaveDate,
           now.timeIntervalSince(lastSave) < Self.temperatureHistorySaveInterval {
            return
        }
        lastTemperatureHistorySaveDate = now
        TemperatureHistoryStore.save(temperatureHistory)
    }
}
