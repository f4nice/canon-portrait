import Foundation

enum CameraLink: String, CaseIterable, Identifiable {
    case automatic = "自动"
    case usb = "USB"
    case wifi = "Wi-Fi"

    private static let preferenceKey = "camera.preferredLink"

    var id: Self { self }

    var usbDiscoveryTime: Duration? {
        switch self {
        case .automatic: return .seconds(2)
        case .usb: return .seconds(6)
        case .wifi: return nil
        }
    }

    var allowsWiFi: Bool { self != .usb }

    static func restored(from defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .automatic
    }

    func persist(in defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.preferenceKey)
    }
}

/// The same event, age, deduplication and rendering rules apply to both links.
protocol CameraPhotoSource: Sendable {
    func pollAddedEvents() async throws -> [String]
    func downloadOriginalJPEG(_ locator: String) async throws -> Data
    func downloadDisplayJPEG(_ locator: String) async throws -> Data
    func currentSettings() async -> CameraSettings
    func writeSetting(_ setting: CCAPISetting, value: String) async throws -> CCAPISetting
    func triggerShutter() async throws
}
extension CCAPIClient: CameraPhotoSource {}

extension CameraPhotoSource {
    /// Only the Wi-Fi link has a reduced copy to offer; over USB the original itself arrives quickly.
    func downloadDisplayJPEG(_ locator: String) async throws -> Data { throw CCAPIError.noJPEG }
}
