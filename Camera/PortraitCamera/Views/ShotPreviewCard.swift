import SwiftUI
import UIKit

/// Timestamp the first display refresh after SwiftUI has installed this particular image.
struct ShotFrameObserver: UIViewRepresentable {
    let id: UUID
    let server: Bool
    let report: (UUID, Bool, ContinuousClock.Instant) -> Void

    final class Marker: UIView {
        var id: UUID?
        var server = false
        var report: ((UUID, Bool, ContinuousClock.Instant) -> Void)?
        private var link: CADisplayLink?
        private var sawVisibleTick = false
        private var delivered = false

        func configure(id: UUID, server: Bool) {
            guard self.id != id || self.server != server else { return }
            stop()
            self.id = id
            self.server = server
            delivered = false
            start()
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { stop() } else { start() }
        }
        private func start() {
            guard window != nil, id != nil, !delivered, link == nil else { return }
            let clock = CADisplayLink(target: self, selector: #selector(tick))
            clock.add(to: .main, forMode: .common)
            link = clock
        }
        func stop() { link?.invalidate(); link = nil; sawVisibleTick = false }
        @objc private func tick() {
            guard let id, let window, !bounds.isEmpty else { return }
            var area = convert(bounds, to: window).intersection(window.bounds)
            var ancestor = superview
            while let view = ancestor {
                if view.isHidden || view.alpha < 0.01 { return }
                if view.clipsToBounds { area = area.intersection(view.convert(view.bounds, to: window)) }
                ancestor = view.superview
            }
            guard !area.isEmpty, window.windowScene?.activationState == .foregroundActive else {
                sawVisibleTick = false
                return
            }
            guard sawVisibleTick else { sawVisibleTick = true; return }
            delivered = true
            stop()
            report?(id, server, .now)
        }
    }

    func makeUIView(context: Context) -> Marker {
        let view = Marker()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }
    func updateUIView(_ view: Marker, context: Context) {
        view.report = report
        view.configure(id: id, server: server)
    }
    static func dismantleUIView(_ view: Marker, coordinator: ()) { view.stop(); view.report = nil }
}

struct ShotPreviewCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let studio = model.studio
        StudioCard(title: "服务器风格与计时", systemImage: "timer") {
            Toggle("相机新照片自动生成服务器预览", isOn: Binding(get: { studio.enabled }, set: { studio.enabled = $0 }))
                .disabled(!studio.isPaired)
                .accessibilityIdentifier("studio.follow")
            HStack {
                Text(studio.connectionMessage).font(.footnote)
                Spacer()
                Button(studio.isChecking ? "连接中…" : "检查连接") { studio.checkConnection() }
                    .disabled(studio.isChecking || !studio.isPaired || studio.busy)
                    .accessibilityIdentifier("studio.check")
            }
            if studio.chartSession != nil {
                Button("取消计时靶") { studio.cancelChart() }
            } else {
                Button("显示曝光计时靶（测一张）") { studio.armChart() }
                    .disabled(!model.eventReady || !model.followEnabled || !studio.isPaired || !studio.enabled || studio.busy)
                    .accessibilityIdentifier("studio.armChart")
            }
            if let message = studio.chartMessage { Text(message).font(.footnote) }
            if let message = studio.message { Text(message).font(.subheadline) }
            if !studio.images.isEmpty {
                HStack {
                    ForEach(["cliptone", "irodori"], id: \.self) { id in
                        if studio.images[id] != nil {
                            Button { studio.select(id) } label: {
                                Label(id == "cliptone" ? "CLIPtone" : "Irodori",
                                      systemImage: studio.selectedEngine == id ? "checkmark.circle.fill" : "circle")
                            }.buttonStyle(.bordered)
                        }
                    }
                }
            }
            if let first = studio.results.first(where: { $0.engine == "siglip" })?.rankings.first {
                Text("SigLIP · 原图最接近「\(first.label)」").font(.subheadline)
            }
            if let t = studio.timing {
                VStack(alignment: .leading, spacing: 5) {
                    interval("曝光计时靶 → 本地首帧", t.exposureMark, t.localFrame)
                    interval("曝光计时靶 → 风格首帧", t.exposureMark, t.serverFrame)
                    interval("新增 JPEG 通知 → 下载完毕", t.notice, t.downloaded)
                    interval("通知 → 手机本地首帧", t.notice, t.localFrame)
                    interval("服务器请求往返", t.sent, t.returned)
                    interval("通知 → 服务器风格首帧", t.notice, t.serverFrame)
                    interval("App 快门点击 → 风格首帧（等待期间单张）", t.appTap, t.serverFrame)
                }
                .font(.subheadline.monospacedDigit())
                .accessibilityIdentifier("studio.timings")
            }
            Text("传送最长边 1280 像素的预览和已应用的风格说明。拍摄计时靶可估算曝光到首帧（靶面每 0.1 秒刷新）。机械按键到曝光的延迟需另测。")
                .font(.footnote).foregroundStyle(StudioTheme.secondaryText)
        }
    }

    @ViewBuilder private func interval(_ title: String, _ start: ContinuousClock.Instant?, _ end: ContinuousClock.Instant?) -> some View {
        if let start, let end {
            Text("\(title)  \(ShotPreviewTiming.seconds(start, end), specifier: "%.2f") 秒")
        }
    }
}
