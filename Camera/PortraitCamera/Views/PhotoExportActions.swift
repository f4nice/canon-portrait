import Photos
import SwiftUI
import UIKit

struct PhotoExportActions: View {
    enum Mode: String { case browse, shoot }
    let mode: Mode
    @Environment(AppModel.self) private var model
    @State private var busy = false
    @State private var message: String?
    @State private var shareItem: ExportedPhoto?
    @State private var stagedForSharing: ExportedPhoto?
    @State private var operation: Task<Void, Never>?

    private var canExport: Bool {
        switch mode {
        case .shoot: return model.studio.localPreview != nil && model.studio.chartSession == nil
        case .browse: return !model.isProcessingPhoto && !model.isApplyingContext && model.browseImage != nil
        }
    }

    private var usesServer: Bool {
        mode == .shoot ? model.studio.selectedEngine != nil : model.selectedBrowseEngine != nil && !model.showingOriginal
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if mode == .browse || canExport {
                ViewThatFits(in: .horizontal) {
                    HStack { saveButton; shareButton }
                    VStack(alignment: .leading) { saveButton; shareButton }
                }
                .disabled(busy || !canExport || stagedForSharing != nil)
            }
            if busy { ProgressView("正在准备全尺寸照片…").font(.footnote) }
            if let message { Text(message).font(.footnote).accessibilityIdentifier("\(mode.rawValue).exportStatus") }
            if canExport && usesServer {
                Text("导出时，你的风格服务器会处理全尺寸照片。")
                    .font(.footnote).foregroundStyle(StudioTheme.secondaryText)
            }
        }
        .sheet(item: $shareItem, onDismiss: {
            stagedForSharing?.remove()
            stagedForSharing = nil
        }) { photo in
            PhotoShareSheet(url: photo.url) { error in
                if let error { message = "分享失败：\(error.localizedDescription)" }
                shareItem = nil
            }
        }
        .onChange(of: model.browseStyles.revision) { _, _ in
            if mode == .browse { operation?.cancel(); message = nil }
        }
        .onDisappear { operation?.cancel() }
    }

    private var saveButton: some View {
        Button { start(save: true) } label: { Label("保存到相册", systemImage: "square.and.arrow.down") }
            .buttonStyle(StudioSecondaryButtonStyle()).accessibilityIdentifier("\(mode.rawValue).save")
    }

    private var shareButton: some View {
        Button { start(save: false) } label: { Label("分享", systemImage: "square.and.arrow.up") }
            .buttonStyle(StudioSecondaryButtonStyle()).accessibilityIdentifier("\(mode.rawValue).share")
    }

    @MainActor private func makeSnapshot() throws -> PhotoExport {
        switch mode {
        case .shoot: return try model.studio.photoExport()
        case .browse: return try model.browseExport()
        }
    }

    @MainActor private func start(save: Bool) {
        guard !busy, shareItem == nil else { return }
        busy = true
        message = nil
        operation = Task {
            defer { busy = false; operation = nil }
            do {
                let snapshot: PhotoExport
                do {
                    snapshot = try makeSnapshot()
                } catch PhotoExportError.originalPending {
                    // A camera photo is shown from its reduced copy; the full-size file comes only now.
                    message = "正在从相机下载原图，可能需要两三分钟，期间不接收新照片…"
                    try await model.fetchOriginalForExport()
                    try Task.checkCancellation()
                    message = nil
                    snapshot = try makeSnapshot()
                }
                if save {
                    let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                    guard status == .authorized || status == .limited else { throw PhotoExportError.permission }
                }
                let photo = try await snapshot.prepare()
                if save {
                    defer { photo.remove() }
                    try Task.checkCancellation()
                    try await PHPhotoLibrary.shared().performChanges {
                        PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: photo.url, options: nil)
                    }
                    message = "已另存「\(photo.url.deletingPathExtension().lastPathComponent)」 · \(photo.width) × \(photo.height)"
                } else if !Task.isCancelled {
                    stagedForSharing = photo
                    shareItem = photo
                } else { photo.remove() }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}

private struct PhotoShareSheet: UIViewControllerRepresentable {
    let url: URL
    let finish: (Error?) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.completionWithItemsHandler = { _, _, _, error in
            DispatchQueue.main.async { finish(error) }
        }
        return sheet
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
