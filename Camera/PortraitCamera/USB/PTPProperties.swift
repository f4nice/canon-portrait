import Foundation

enum PTPOperation: UInt16 {
    case deviceInfo = 0x1001, capture = 0x100E, propertyDescription = 0x1014, setProperty = 0x1016
}

enum PTPProperty: UInt16 {
    case whiteBalance = 0x5005, exposure = 0x5010

    init?(name: String) {
        switch name {
        case CCAPIName.exposure: self = .exposure
        case CCAPIName.whiteBalance: self = .whiteBalance
        default: return nil
        }
    }

    func token(_ value: UInt16) -> String? {
        switch self {
        case .exposure:
            return String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"),
                          Double(Int16(bitPattern: value)) / 1000)
        case .whiteBalance:
            return [2: "auto", 4: "daylight", 5: "fluorescent", 6: "tungsten", 7: "flash"][value]
        }
    }
}

private enum PTPDataError: Error { case invalid }

/// PTP datasets are little endian and are not necessarily aligned.
private struct PTPReader {
    let bytes: [UInt8]
    var index = 0

    init(_ data: Data) { bytes = Array(data) }
    mutating func byte() throws -> UInt8 {
        guard index < bytes.count else { throw PTPDataError.invalid }
        defer { index += 1 }
        return bytes[index]
    }
    mutating func word() throws -> UInt16 { try UInt16(byte()) | UInt16(byte()) << 8 }
    mutating func dword() throws -> UInt32 { try UInt32(word()) | UInt32(word()) << 16 }
    mutating func words(_ count: UInt32) throws -> [UInt16] {
        guard count <= (bytes.count - index) / 2 else { throw PTPDataError.invalid }
        return try (0..<count).map { _ in try word() }
    }
}

struct PTPAbilities {
    private var operations = Set<UInt16>()
    private var properties = Set<UInt16>()
    init() {}
    init(deviceInfo: Data) throws {
        var r = PTPReader(deviceInfo)
        _ = try r.word() // PTP standard version
        _ = try r.dword() // Vendor extension ID
        _ = try r.word() // Vendor extension version
        let chars = try r.byte()
        _ = try r.words(UInt32(chars))
        _ = try r.word() // Functional mode
        let operationCount = try r.dword()
        operations = Set(try r.words(operationCount))
        let eventCount = try r.dword()
        _ = try r.words(eventCount)
        let propertyCount = try r.dword()
        properties = Set(try r.words(propertyCount))
    }
    var canCapture: Bool { operations.contains(PTPOperation.capture.rawValue) }
    func canRead(_ p: PTPProperty) -> Bool {
        properties.contains(p.rawValue) && operations.contains(PTPOperation.propertyDescription.rawValue)
    }
    func canWrite(_ p: PTPProperty) -> Bool { canRead(p) && operations.contains(PTPOperation.setProperty.rawValue) }

    static func word(_ n: UInt16) -> Data { Data([UInt8(truncatingIfNeeded: n), UInt8(n >> 8)]) }
    private static func dword(_ n: UInt32) -> Data { word(UInt16(truncatingIfNeeded: n)) + word(UInt16(n >> 16)) }
    static func command(_ operation: PTPOperation, _ parameters: [UInt32], id: UInt32) -> Data {
        var packet = dword(UInt32(12 + parameters.count * 4)) + word(1) + word(operation.rawValue) + dword(id)
        for p in parameters { packet.append(dword(p)) }
        return packet
    }
    static func succeeded(_ reply: Data) -> Bool {
        var r = PTPReader(reply)
        guard reply.count >= 12, (try? r.dword()) == UInt32(reply.count), (try? r.word()) == 3 else { return false }
        return (try? r.word()) == 0x2001
    }
}

struct PTPSetting {
    let setting: CCAPISetting
    let writable: [String: UInt16]

    init(_ kind: PTPProperty, data: Data) throws {
        var r = PTPReader(data)
        guard try r.word() == kind.rawValue, try r.word() == (kind == .exposure ? 3 : 4) else { throw PTPDataError.invalid }
        let canWrite = try r.byte() == 1
        _ = try r.word() // factory value
        let rawCurrent = try r.word()
        let current = kind.token(rawCurrent) ?? String(format: "0x%04X", rawCurrent)
        var values: [UInt16] = []
        switch try r.byte() {
        case 0: break
        case 1:
            let lo = try r.word(), hi = try r.word(), step = try r.word()
            let low = kind == .exposure ? Int(Int16(bitPattern: lo)) : Int(lo)
            let high = kind == .exposure ? Int(Int16(bitPattern: hi)) : Int(hi)
            guard step > 0, high >= low else { throw PTPDataError.invalid }
            // A large or malformed range is display-only.
            if (high - low) / Int(step) < 1024 {
                values = stride(from: low, through: high, by: Int(step)).map { UInt16(truncatingIfNeeded: $0) }
            }
        case 2:
            let count = try r.word()
            values = try r.words(UInt32(count))
        default: throw PTPDataError.invalid
        }
        var allowed: [String: UInt16] = [:]
        if canWrite {
            for value in values { if let token = kind.token(value) { allowed[token] = value } }
        }
        writable = allowed
        setting = CCAPISetting(name: kind == .exposure ? CCAPIName.exposure : CCAPIName.whiteBalance,
                               version: "PTP", value: current, ability: allowed.keys.sorted())
    }
}
