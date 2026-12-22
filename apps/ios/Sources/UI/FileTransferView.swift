import PhotosUI
import SwiftUI

/// Files that move between the Mac and this device, at the top of the desktop.
struct FileTransferView: View {
  let session: SessionModel

  var body: some View {
    let files = session.files
    let uploads = session.uploads
    VStack(spacing: 8) {
      if let transfer = files.transfer {
        TransferBanner {
          TransferProgress(
            title: "Copying \(transfer.name)", fraction: transfer.fraction,
            cancel: session.cancelDownloads)
        }
      } else if !files.draggedPaths.isEmpty {
        TransferBanner(highlighted: files.isOverSaveArea) {
          TransferLabel(
            title: "Drop to save on this device", detail: files.draggedName,
            symbol: "square.and.arrow.down"
          ).accessibilityIdentifier("save-area")
        }
        .onGeometryChange(for: CGRect.self) {
          $0.frame(in: .global)
        } action: {
          files.saveArea = $0
        }
        .sensoryFeedback(.selection, trigger: files.isOverSaveArea)
      }
      switch uploads.phase {
      case .idle: EmptyView()
      case .preparing:
        TransferBanner {
          TransferProgress(title: "Reading files…", fraction: nil, cancel: uploads.cancel)
        }
      case .placing:
        TransferBanner {
          HStack(spacing: 16) {
            TransferLabel(
              title: session.desktopTouchMode == .trackpad || session.laptopInput == .trackpad
                ? "Move the pointer to a folder, then tap" : "Tap the desktop or a folder",
              detail: uploads.name, symbol: "square.and.arrow.up")
            Spacer(minLength: 0)
            Button("Cancel", action: uploads.cancel).buttonStyle(.bordered)
          }
        }.accessibilityIdentifier("place-files")
      case .hovering:
        TransferBanner {
          TransferLabel(
            title: "Drop on the desktop or a folder", detail: uploads.name,
            symbol: "square.and.arrow.up")
        }
      case .dropping, .copying:
        TransferBanner {
          TransferProgress(
            title: "Sending \(uploads.name)", fraction: uploads.fraction, cancel: uploads.cancel)
        }
      case .finished:
        TransferBanner {
          TransferLabel(title: "Sent to the Mac", detail: uploads.name, symbol: "checkmark.circle")
        }
      }
    }
    .padding(8)
  }
}

private struct TransferBanner<Content: View>: View {
  var highlighted = false
  @ViewBuilder let content: Content

  var body: some View {
    content
      .padding(.horizontal, 20)
      .frame(maxWidth: 420, minHeight: 44)
      .padding(.vertical, 10)
      .background(
        highlighted ? AnyShapeStyle(.tint) : AnyShapeStyle(.regularMaterial),
        in: .rect(cornerRadius: 20, style: .continuous)
      )
      .foregroundStyle(highlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
      .fixedSize(horizontal: false, vertical: true)
  }
}

private struct TransferLabel: View {
  let title: LocalizedStringKey
  let detail: String
  let symbol: String

  var body: some View {
    Label {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.headline)
        Text(verbatim: detail).font(.subheadline).lineLimit(1).truncationMode(.middle)
      }
    } icon: {
      Image(systemName: symbol).font(.title2)
    }
    .accessibilityElement(children: .combine)
  }
}

private struct TransferProgress: View {
  let title: LocalizedStringKey
  let fraction: Double?
  let cancel: () -> Void

  var body: some View {
    HStack(spacing: 16) {
      ProgressView(value: fraction) {
        Text(title).font(.subheadline).lineLimit(1).truncationMode(.middle)
      }
      Button("Cancel", action: cancel).buttonStyle(.bordered)
    }
  }
}

/// Offers this device's files and photos and explains what went wrong.
struct FileTransferSheets: ViewModifier {
  let session: SessionModel
  @State private var photos: [PhotosPickerItem] = []

  private func presents(_ picker: FileUploads.Picker) -> Binding<Bool> {
    Binding(
      get: { session.uploads.picker == picker },
      set: { if !$0, session.uploads.picker == picker { session.uploads.picker = nil } })
  }

  private var problem: Binding<Bool> {
    Binding(
      get: {
        (session.files.problem != nil && session.files.arrival == nil)
          || session.uploads.problem != nil
      },
      set: {
        if !$0 {
          session.files.problem = nil
          session.uploads.problem = nil
        }
      })
  }

  func body(content: Content) -> some View {
    content
      .fileImporter(
        isPresented: presents(.files), allowedContentTypes: [.item, .folder],
        allowsMultipleSelection: true
      ) { result in
        switch result {
        case .success(let urls) where !urls.isEmpty:
          session.uploads.prepare { try UploadSources.copy(urls, into: $0) }
        case .success: break
        case .failure: session.uploads.problem = UploadFailure.unreadable.message
        }
      }
      .photosPicker(
        isPresented: presents(.photos), selection: $photos, matching: .any(of: [.images, .videos])
      )
      .onChange(of: photos) { _, chosen in
        guard !chosen.isEmpty else { return }
        photos = []
        session.uploads.prepare { try await UploadSources.load(chosen, into: $0) }
      }
      .sheet(
        item: Binding(
          get: { session.files.arrival }, set: { if $0 == nil { session.files.removeArrival() } })
      ) { arrival in
        FileShareSheet(files: arrival.files, finished: session.files.removeArrival)
          .presentationDetents([.medium, .large])
      }
      .alert("Could not copy files", isPresented: problem) {
        Button("OK", role: .cancel) {}
      } message: {
        Text(session.files.problem ?? session.uploads.problem ?? "")
      }
  }
}

/// Lets the user store, send or open the copied files.
struct FileShareSheet: UIViewControllerRepresentable {
  let files: [URL]
  let finished: () -> Void

  func makeUIViewController(context: Context) -> UIActivityViewController {
    let controller = UIActivityViewController(activityItems: files, applicationActivities: nil)
    // The files are deleted afterwards, so a later paste would find nothing.
    controller.excludedActivityTypes = [.copyToPasteboard]
    controller.completionWithItemsHandler = { _, completed, _, _ in
      if completed { finished() }
    }
    return controller
  }

  func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
