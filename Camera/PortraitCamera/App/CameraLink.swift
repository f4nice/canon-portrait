import Foundation

enum CameraLink: String, CaseIterable, Identifiable {
    case automatic = "自动"
    case usb = "USB"
    case wifi = "Wi-Fi"

    var id: Self { self }
}

/// The same event, age, deduplication and rendering rules apply to both links.
protocol CameraPhotoSource: Sendable {
    func pollAddedEvents() async throws -> [String]
    func downloadOriginalJPEG(_ locator: String) async throws -> Data
    func currentSettings() async -> CameraSettings
    func writeSetting(_ setting: CCAPISetting, value: String) async throws -> CCAPISetting
    func triggerShutter() async throws
}
extension CCAPIClient: CameraPhotoSource {}
