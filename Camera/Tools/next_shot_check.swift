import Foundation

// Foundation-only: compile with CCAPIModels, CCAPIParsing, ExposureHeuristics,
// and NextShotPlanner. ImageIO fixture checks belong to the Mac render checks.
private var checkCount = 0

private func expect(_ condition: @autoclosure () -> Bool, line: UInt = #line) {
    checkCount += 1
    if !condition() { fatalError("next-shot check failed at line \(line)") }
}

private func setting(_ name: String, _ value: String, _ ability: [String]) -> CCAPISetting {
    CCAPISetting(name: name, version: "ver100", value: value, ability: ability)
}

private func settings(ev: String = "0", wb: String = "auto", evAbility: [String]? = nil,
                      wbAbility: [String]? = nil) -> CameraSettings {
    CameraSettings(
        exposure: setting(CCAPIName.exposure, ev, evAbility ?? ["-1", "-2/3", "-1/3", "0", "+1/3", "+2/3", "+1"]),
        whiteBalance: setting(CCAPIName.whiteBalance, wb, wbAbility ?? ["auto", "awbwhite", "daylight", "cloudy"])
    )
}

private func suggestion(_ delta: Double = 0.7, _ wb: [String] = []) -> ExposureSuggestion {
    ExposureSuggestion(exposureDeltaStops: delta, whiteBalanceCandidates: wb,
                       flash: .noFlash, exposureText: "测试建议")
}

private func plan(_ advice: ExposureSuggestion = suggestion(), baseline: CameraSettings = settings(),
                  current: CameraSettings = settings(), bias: Double? = 0, autoWB: Bool? = true) -> NextShotPlan {
    NextShotPlanner.plan(suggestion: advice, baseline: baseline, current: current,
                         metadata: CameraPhotoMetadata(exposureBiasStops: bias, isAutoWhiteBalance: autoWB))
}

private func run() {
    let valid = plan()
    expect(valid.changes.count == 1)
    expect(valid.changes.first?.setting.name == CCAPIName.exposure)
    expect(valid.changes.first?.value == "+2/3")
    expect(valid.changes.first?.setting == settings().exposure)

    let missingEXIF = plan(bias: nil)
    expect(missingEXIF.changes.isEmpty)
    expect(missingEXIF.notes.contains { $0.contains("EXIF") })
    expect(plan(bias: .nan).changes.isEmpty)
    expect(plan(bias: .infinity).changes.isEmpty)
    expect(plan(bias: 1).changes.isEmpty)
    expect(plan(bias: 0.15).changes.count == 1)
    expect(plan(bias: 0.151).changes.isEmpty)

    let manualEV = plan(current: settings(ev: "+1/3"), bias: 1.0 / 3.0)
    expect(manualEV.changes.isEmpty)
    expect(manualEV.notes.contains { $0.contains("已改变") })
    // A snapshot change remains a change even if alternate formatting parses equally.
    expect(plan(baseline: settings(ev: "+0.0"), current: settings(ev: "0")).changes.isEmpty)
    expect(plan(current: settings(ev: "unknown")).changes.isEmpty)
    expect(plan(baseline: settings(ev: "NaN"), current: settings(ev: "NaN")).changes.isEmpty)

    let noEV = CameraSettings(whiteBalance: settings().whiteBalance)
    expect(plan(baseline: noEV, current: noEV).changes.isEmpty)
    expect(plan(current: settings(evAbility: [])).changes.isEmpty)
    expect(plan(current: settings(evAbility: ["NaN", "unknown"])).changes.isEmpty)
    expect(plan(current: settings(evAbility: ["-1", "0", "+1"])).changes.isEmpty)
    expect(plan(suggestion(2), current: settings(evAbility: ["0", "+1", "+2"])).changes.isEmpty)
    expect(plan(suggestion(-2), current: settings(evAbility: ["-2", "-1", "0"])).changes.isEmpty)
    expect(plan(suggestion(2)).changes.first?.value == "+2/3")
    expect(plan(suggestion(-2)).changes.first?.value == "-2/3")
    expect(plan(suggestion(0)).changes.isEmpty) // dark-style intent must survive
    expect(plan(suggestion(0.03)).changes.isEmpty)
    expect(plan(suggestion(.nan)).changes.isEmpty)
    expect(plan(suggestion(.infinity)).changes.isEmpty)
    expect(plan(suggestion(-0.7), current: settings(evAbility: ["0", "+1/3"])).changes.isEmpty)
    expect(plan(suggestion(0.7), current: settings(evAbility: ["-1/3", "0"])).changes.isEmpty)

    let offset = settings(ev: "+1", evAbility: ["0", "+1", "+1 1/3", "+1 2/3", "+2"])
    expect(plan(baseline: offset, current: offset, bias: 1).changes.first?.value == "+1 2/3")
    let decimals = settings(ev: "0", evAbility: ["0", "+0.7", "+0.71", "+1"])
    expect(plan(suggestion(2), baseline: decimals, current: decimals).changes.first?.value == "+0.7")
    expect(plan(suggestion(2), current: settings(evAbility: ["0", "+0.71"])).changes.isEmpty)
    // Use only the most recently read ability, never the baseline's old list.
    expect(plan(current: settings(evAbility: ["0", "+1/3"])).changes.first?.value == "+1/3")

    let wbOnly = suggestion(0, ["cloudy", "daylight", "auto"])
    let wbPlan = plan(wbOnly)
    expect(wbPlan.changes.count == 1)
    expect(wbPlan.changes.first?.setting.name == CCAPIName.whiteBalance)
    expect(wbPlan.changes.first?.value == "cloudy")
    expect(plan(wbOnly, autoWB: nil).changes.isEmpty)
    expect(plan(wbOnly, autoWB: false).changes.isEmpty)
    expect(plan(wbOnly, baseline: settings(wb: "daylight"), current: settings(wb: "daylight")).changes.isEmpty)
    expect(plan(wbOnly, current: settings(wb: "awbwhite")).changes.isEmpty)
    let whiteAuto = settings(wb: "awbwhite")
    expect(plan(wbOnly, baseline: whiteAuto, current: whiteAuto).changes.first?.value == "cloudy")
    expect(plan(wbOnly, current: settings(wbAbility: [])).changes.isEmpty)
    expect(plan(wbOnly, current: settings(wbAbility: ["auto", "shade"])).changes.isEmpty)
    expect(plan(suggestion(0, ["auto", "cloudy"])).changes.isEmpty)
    expect(plan(suggestion(0, [])).changes.isEmpty) // style intentionally disables WB changes
    expect(plan(wbOnly, current: settings(wbAbility: ["auto", "daylight"])).changes.first?.value == "daylight")
    expect(plan(wbOnly, current: CameraSettings(exposure: settings().exposure)).changes.isEmpty)

    let both = plan(suggestion(0.7, ["cloudy"]))
    expect(both.changes.map(\.setting.name) == [CCAPIName.exposure, CCAPIName.whiteBalance])
    expect(both.changes.allSatisfy { $0.setting.ability.contains($0.value) })
    // Missing evidence for one setting must not manufacture or suppress evidence for the other.
    expect(plan(suggestion(0.7, ["cloudy"]), bias: nil).changes.map(\.setting.name) == [CCAPIName.whiteBalance])
    expect(plan(suggestion(0.7, ["cloudy"]), autoWB: nil).changes.map(\.setting.name) == [CCAPIName.exposure])
    expect(both.changes.allSatisfy { [CCAPIName.exposure, CCAPIName.whiteBalance].contains($0.setting.name) })

    var wronglyNamed = settings()
    wronglyNamed.exposure?.name = CCAPIName.iso
    wronglyNamed.whiteBalance?.name = CCAPIName.shutter
    expect(plan(suggestion(0.7, ["cloudy"]), baseline: wronglyNamed, current: wronglyNamed).changes.isEmpty)

    // Every parsable emitted EV stays inside the per-photo limit, across sparse abilities.
    for currentEV in [-2.0, -0.3, 0.0, 0.7, 2.0] {
        for delta in [-3.0, -0.7, -0.2, 0.0, 0.2, 0.7, 3.0] {
            let camera = settings(ev: String(currentEV), evAbility: ["-3", "-2", "-1", "-0.3", "0", "+0.3", "+0.7", "+1", "+2", "+3"])
            let result = plan(suggestion(delta), baseline: camera, current: camera, bias: currentEV)
            for change in result.changes {
                let written = ExposureHeuristics.parseExposureStops(change.value)!
                expect(abs(written - currentEV) <= 0.7 + 0.000000001)
                expect(camera.exposure!.ability.contains(change.value))
                expect((written - currentEV) * delta > 0)
            }
        }
    }
}

@main
struct NextShotCheck {
    static func main() {
        run()
        print("next-shot checks passed (\(checkCount))")
    }
}
