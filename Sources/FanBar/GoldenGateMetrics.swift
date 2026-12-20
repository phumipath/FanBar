import Foundation

public struct GoldenGateMetrics: Equatable {
    public let cpuTemp: Double?
    public let fanRPM: Int?
    public let powerWatts: Double?
    public let modeName: String

    public init(cpuTemp: Double?, fanRPM: Int?, powerWatts: Double?, modeName: String) {
        self.cpuTemp = cpuTemp
        self.fanRPM = fanRPM
        self.powerWatts = powerWatts
        self.modeName = modeName
    }

    /// ข้อความสั้นสำหรับแสดงบนปุ่ม Touch Bar
    public var touchBarSummary: String {
        let tempText = cpuTemp.map { String(format: "%.0f°C", $0) } ?? "--°C"
        let rpmText = fanRPM.map { "\($0) RPM" } ?? "-- RPM"
        return "\(tempText) · \(rpmText)"
    }
}
