import Foundation

// Not part of the iOS app target. Compile with the Foundation sources to check CCAPI parsing and exposure rules.

func expect(_ condition: @autoclosure () -> Bool, line: UInt = #line) {
    if !condition() {
        fatalError("check failed at line \(line)")
    }
}

func run() throws {
    expect(ExposureHeuristics.parseExposureStops("+0.0") == 0)
    expect(ExposureHeuristics.parseExposureStops("0") == 0)
    expect(abs((ExposureHeuristics.parseExposureStops("+2/3") ?? 99) - (2.0 / 3.0)) < 0.0001)
    expect(abs((ExposureHeuristics.parseExposureStops("+1 1/3") ?? 99) - (1.0 + 1.0 / 3.0)) < 0.0001)
    expect(abs((ExposureHeuristics.parseExposureStops("-1/3") ?? 99) + (1.0 / 3.0)) < 0.0001)
    expect(abs((ExposureHeuristics.parseExposureStops("−1.0") ?? 99) + 1) < 0.0001)
    expect(ExposureHeuristics.parseExposureStops("f5.6") == nil)
    expect(ExposureHeuristics.parseExposureStops("+") == nil)

    let thirds = ["-1", "-2/3", "-1/3", "0", "+1/3", "+2/3", "+1"]
    expect(ExposureHeuristics.nearestExposureValue(targetStops: 0.7, ability: thirds) == "+2/3")
    expect(ExposureHeuristics.exposureValueToApply(current: "0", deltaStops: 0.7, ability: thirds) == "+2/3")
    expect(ExposureHeuristics.exposureValueToApply(current: "+2/3", deltaStops: 0.03, ability: thirds) == nil)

    let decimals = ["-1.0", "+0.0", "+0.3", "+0.7", "+1.0"]
    expect(ExposureHeuristics.nearestExposureValue(targetStops: 0.4, ability: decimals) == "+0.3")
    expect(ExposureHeuristics.exposureValueToApply(current: "+0.0", deltaStops: 0.4, ability: decimals) == "+0.3")
    expect(ExposureHeuristics.exposureValueToApply(current: "+0.3", deltaStops: 0.1, ability: decimals) == nil)
    expect(ExposureHeuristics.exposureValueToApply(current: "unknown", deltaStops: 0.7, ability: decimals) == nil)
    expect(ExposureHeuristics.exposureValueToApply(current: "NaN", deltaStops: 0.7, ability: decimals) == nil)
    expect(ExposureHeuristics.exposureValueToApply(current: "0", deltaStops: .infinity, ability: decimals) == nil)

    let versions = CCAPIParsing.versions(
        in: Data(#"{"ver100":[{"url":"/ccapi/ver100/deviceinformation"}],"ver110":[]}"#.utf8)
    )
    expect(versions == ["ver110", "ver100"])

    let apiList = Data(#"{"ver100":[{"path":"/ccapi/ver100/event/monitoring","get":true},{"path":"/ccapi/ver100/event/polling","get":false}],"ver110":[{"url":"https://camera.invalid/ccapi/ver110/event/polling","get":true,"delete":true}],"ver140":[{"path":"/ccapi/ver140/contents","get":true}]}"#.utf8)
    expect(CCAPIParsing.eventPollingVersions(in: apiList) == ["ver110"])
    expect(CCAPIParsing.eventPollingVersions(in: Data(#"{"value":"No list of APIs"}"#.utf8)).isEmpty)

    let setting = try CCAPIParsing.setting(
        from: Data(#"{"value":"+0.0","ability":["+0.0","+1/3"]}"#.utf8)
    )
    expect(setting.value == "+0.0")
    expect(setting.ability == ["+0.0", "+1/3"])

    let device = CCAPIParsing.device(
        from: Data(#"{"productname":"Canon EOS R5m2","firmwareversion":"1.0.1","serialnumber":"hidden"}"#.utf8)
    )
    expect(device.productName == "Canon EOS R5m2")
    expect(device.firmwareVersion == "1.0.1")

    expect(CCAPIParsing.batteryLevel(from: Data(#"{"batterylist":[{"level":"80"}]}"#.utf8)) == "80")

    let added = CCAPIParsing.addedContents(
        from: Data(#"{"addedcontents":["http://192.168.1.2:8080/ccapi/ver100/contents/sd/100CANON/IMG_0001.JPG","http://192.168.1.2:8080/ccapi/ver100/contents/sd/100CANON/IMG_0001.CR3"]}"#.utf8)
    )
    expect(added.filter(CCAPIParsing.isJPEGLocator) == ["http://192.168.1.2:8080/ccapi/ver100/contents/sd/100CANON/IMG_0001.JPG"])
    expect(CCAPIParsing.isMediaLocator("http://192.168.1.2:8080/ccapi/ver100/contents/sd/100CANON/IMG_0001.CR3"))
    expect(!CCAPIParsing.isMediaLocator("/ccapi/ver100/contents/sd/100CANON"))

    var thumbnail = [UInt8]()
    thumbnail += [0xFF, 0xD8]
    thumbnail += [0xFF, 0xE0, 0x00, 0x08, 0x00, 0x00, 0xFF, 0xD9, 0x00, 0x00]
    thumbnail += [0xFF, 0xDA, 0x00, 0x02, 0x11, 0x22]
    thumbnail += [0xFF, 0xD9]
    expect(CCAPIParsing.firstJPEG(in: Data(thumbnail)) == Data(thumbnail))
    expect(CCAPIParsing.firstJPEG(in: Data([0xFF, 0xD8, 0xFF, 0xD9])) == Data([0xFF, 0xD8, 0xFF, 0xD9]))
    expect(CCAPIParsing.firstJPEG(in: Data([0x00, 0xFF, 0xD8, 0xFF, 0xD9])) == Data([0xFF, 0xD8, 0xFF, 0xD9]))
    expect(CCAPIParsing.firstJPEG(in: Data([0x01, 0x02, 0x03])) == nil)

    let dark = LuminanceStats(
        mean: 0.20,
        shadowFraction: 0.70,
        highlightFraction: 0.01,
        bins: [8, 0, 0, 0, 0, 0, 0, 0],
        faceMean: 0.18,
        whiteBalanceSample: RGBSample(red: 0.2, green: 0.2, blue: 0.2)
    )
    expect(ExposureHeuristics.suggest(from: dark).flash == .useFlash)

    let dim = LuminanceStats(
        mean: 0.50,
        shadowFraction: 0.20,
        highlightFraction: 0.02,
        bins: [1, 1, 1, 1, 1, 1, 1, 1],
        faceMean: 0.36,
        whiteBalanceSample: RGBSample(red: 0.4, green: 0.4, blue: 0.4)
    )
    expect(ExposureHeuristics.suggest(from: dim).flash == .fill)

    let bright = LuminanceStats(
        mean: 0.62,
        shadowFraction: 0.05,
        highlightFraction: 0.02,
        bins: [1, 1, 1, 1, 1, 1, 1, 1],
        faceMean: 0.60,
        whiteBalanceSample: RGBSample(red: 0.6, green: 0.6, blue: 0.6)
    )
    expect(ExposureHeuristics.suggest(from: bright).flash == .noFlash)

    // A frame that is already correctly exposed must preserve a nonzero camera compensation.
    var correctlyExposed = bright
    correctlyExposed.faceMean = 0.58
    let noChange = ExposureHeuristics.suggest(from: correctlyExposed).exposureDeltaStops
    expect(abs(noChange) < 0.0001)
    expect(ExposureHeuristics.exposureValueToApply(current: "+1", deltaStops: noChange, ability: thirds) == nil)
    expect(ExposureHeuristics.exposureValueToApply(current: "-1", deltaStops: noChange, ability: thirds) == nil)

    // A still-dim frame at +1 EV needs a higher absolute compensation, not a reset below +1.
    var stillDim = bright
    stillDim.mean = 0.40
    stillDim.faceMean = 0.40
    let brighten = ExposureHeuristics.suggest(from: stillDim).exposureDeltaStops
    let extendedThirds = ["-1", "0", "+1", "+1 1/3", "+1 2/3", "+2"]
    expect(brighten > 0.5 && brighten < 0.6)
    expect(ExposureHeuristics.exposureValueToApply(current: "+1", deltaStops: brighten, ability: extendedThirds) == "+1 2/3")

    // A dark background must not override a well-lit face, but remains a fallback without a face.
    var darkBackground = bright
    darkBackground.mean = 0.25
    darkBackground.shadowFraction = 0.70
    expect(ExposureHeuristics.suggest(from: darkBackground).flash == .noFlash)
    darkBackground.faceMean = nil
    darkBackground.mean = 0.40
    expect(ExposureHeuristics.suggest(from: darkBackground).flash == .useFlash)

    let warmCast = RGBSample(red: 0.72, green: 0.55, blue: 0.45)
    expect(ExposureHeuristics.whiteBalanceCandidates(for: warmCast).first == "auto")
    let coolCast = RGBSample(red: 0.30, green: 0.40, blue: 0.55)
    expect(ExposureHeuristics.whiteBalanceCandidates(for: coolCast).first == "cloudy")
    expect(ExposureHeuristics.whiteBalanceToApply(current: "tungsten", candidates: ["cloudy", "auto"], ability: ["auto", "daylight", "cloudy"]) == "cloudy")
    expect(ExposureHeuristics.whiteBalanceToApply(current: "cloudy", candidates: ["cloudy", "auto"], ability: ["cloudy"]) == nil)
    expect(ExposureHeuristics.whiteBalanceToApply(current: "auto", candidates: ["cloudy"], ability: ["auto", "daylight"]) == nil)

    let full = RectMath.visionBoxToTopLeft(x: 0, y: 0, width: 1, height: 1, imageWidth: 100, imageHeight: 50)
    expect(full == PixelRect(x: 0, y: 0, width: 100, height: 50))
    let lowerLeft = RectMath.visionBoxToTopLeft(x: 0, y: 0, width: 0.5, height: 0.5, imageWidth: 100, imageHeight: 50)
    expect(lowerLeft == PixelRect(x: 0, y: 25, width: 50, height: 25))

    let root = try CameraAddress.rootURL(from: "http://192.168.1.2:8080/ccapi/ver100")
    expect(root.host == "192.168.1.2")
    expect(root.port == 8080)
    expect(root.path.isEmpty || root.path == "/")
    let paired = try CameraAddress.rootURL(from: "https://192.0.2.1:443/ccapi")
    expect(CameraAddress.initialAddress(saved: nil, paired: nil).isEmpty)
    expect(CameraAddress.initialAddress(saved: nil, paired: paired) == "https://192.0.2.1:443")
    expect(CameraAddress.initialAddress(saved: "http://192.0.2.9:8800/ccapi", paired: paired) == "http://192.0.2.9:8800")
    expect(CameraAddress.initialAddress(saved: "ftp://wrong", paired: paired) == "https://192.0.2.1:443")
    let bare = try CameraAddress.rootURL(from: "192.168.1.2")
    expect(bare.scheme == "http")
    expect(bare.port == 8080)
    let secure = try CameraAddress.rootURL(from: "https://192.0.2.44/ccapi")
    expect(secure.port == 443)
    do {
        _ = try CameraAddress.rootURL(from: "ftp://192.168.1.2")
        expect(false)
    } catch CCAPIError.invalidAddress {
    }
    expect(CCAPIText.whiteBalance("cloudy") == "阴天")
    expect(CCAPIError.noJPEG.userMessage.contains("JPEG"))
}

@main
struct LogicCheck {
    static func main() {
        do {
            try run()
            print("logic checks passed")
        } catch {
            fatalError("unexpected error \(error)")
        }
    }
}
