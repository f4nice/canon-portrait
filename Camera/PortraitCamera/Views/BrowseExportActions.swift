import Photos
import SwiftUI
import UIKit

struct BrowseExportActions: View {
    @Environment(AppModel.self) private var model
    @State private var busy = false
    @State private var message: String?
    @State private var shareItem: ExportedPhoto?
    @State private var stagedForSharing: ExportedPhoto?
    @State private var operation: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { saveButton; shareButton }
                VStack(alignment: .leading) { saveButton; shareButton }
            }
            .disabled(busy || model.isProcessingPhoto || model.isApplyingContext || model.browseImage == nil)
            if busy { ProgressView("正在准备全尺寸照片…").font(.footnote) }
            if let message { Text(message).font(.footnote).accessibilityIdentifier("browse.exportStatus") }
            if model.selectedBrowseEngine != nil && !model.showingOriginal {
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
        .onChange(of: model.browseStyles.revision) { _, _ in operation?.cancel(); message = nil }
        .onDisappear { operation?.cancel() }
    }

    private var saveButton: some View {
        Button { start(save: true) } label: { Label("保存到相册", systemImage: "square.and.arrow.down") }
            .buttonStyle(StudioSecondaryButtonStyle()).accessibilityIdentifier("browse.save")
    }

    private var shareButton: some View {
        Button { start(save: false) } label: { Label("分享", systemImage: "square.and.arrow.up") }
            .buttonStyle(StudioSecondaryButtonStyle()).accessibilityIdentifier("browse.share")
    }

    @MainActor private func start(save: Bool) {
        guard !busy, shareItem == nil else { return }
        let snapshot: BrowsePhotoExport
        do { snapshot = try model.browseExport() } catch { message = error.localizedDescription; return }
        busy = true
        message = nil
        operation = Task {
            defer { busy = false; operation = nil }
            do {
                if save {
                    let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                    guard status == .authorized || status == .limited else { throw BrowseExportError.permission }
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
