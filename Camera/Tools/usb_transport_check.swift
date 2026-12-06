import Foundation

@main
enum USBTransportCheck {
    static func main() throws {
        func w(_ n: UInt16) -> Data { PTPAbilities.word(n) }
        // GetDeviceInfo with a short vendor string, four operations and two properties.
        var info = w(100) + Data([0, 0, 0, 0]) + w(100) + Data([2, 65, 0, 0, 0]) + w(0)
        info += Data([4, 0, 0, 0]) + w(0x1001) + w(0x100E) + w(0x1014) + w(0x1016)
        info += Data([0, 0, 0, 0, 2, 0, 0, 0]) + w(0x5010) + w(0x5005)
        let abilities = try PTPAbilities(deviceInfo: info)
        precondition(abilities.canCapture && abilities.canWrite(.exposure) && abilities.canWrite(.whiteBalance))
        precondition(!PTPAbilities().canCapture && !PTPAbilities().canWrite(.exposure))
        precondition((try? PTPAbilities(deviceInfo: info.dropLast())) == nil)
        let range = w(0x5010) + w(3) + Data([1]) + w(0) + w(0) + Data([1])
        let ev = try PTPSetting(.exposure, data: range + w(UInt16(bitPattern: -1000)) + w(1000) + w(500))
        precondition(ev.writable["-0.500"] == UInt16(bitPattern: -500) && ev.writable["1.500"] == nil)
        var wb = w(0x5005) + w(4) + Data([1]) + w(2) + w(2)
        wb += Data([2]) + w(3) + w(2) + w(4) + w(0x8001)
        let parsed = try PTPSetting(.whiteBalance, data: wb)
        precondition(parsed.setting.value == "auto" && parsed.writable == ["auto": 2, "daylight": 4])
        var readonly = wb
        readonly[4] = 0
        let readonlySetting = try PTPSetting(.whiteBalance, data: readonly)
        precondition(readonlySetting.writable.isEmpty)
        precondition((try? PTPSetting(.whiteBalance, data: wb.dropLast())) == nil)
        let reply = Data([12,0,0,0,3,0,1,32,1,0,0,0])
        precondition(PTPAbilities.succeeded(reply) && !PTPAbilities.succeeded(reply.dropLast()))
        precondition(PTPAbilities.command(.setProperty,[0x5010],id: 1) == Data([16,0,0,0,1,0,22,16,1,0,0,0,16,80,0,0]))
        print("USB PTP capabilities, command encoding, bounded property ranges, read-only properties and malformed replies passed")
    }
}
