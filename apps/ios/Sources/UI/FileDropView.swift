import SwiftUI

/// Takes files dragged on the Mac and shows their copy to this device.
struct FileDropView: View {
  let files: FileDownloads
  let cancel: () -> Void

  var body: some View {
    Group {
      if let transfer = files.transfer {
        copying(transfer)
      } else if !files.draggedPaths.isEmpty {
        saveArea
      }
    }
    .padding(.horizontal, 20)
    .frame(maxWidth: 420, minHeight: 44)
    .padding(.vertical, 10)
    .background(
      files.isOverSaveArea ? AnyShapeStyle(.tint) : AnyShapeStyle(.regularMaterial),
      in: .rect(cornerRadius: 20, style: .continuous)
    )
    .foregroundStyle(files.isOverSaveArea ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
    .fixedSize(horizontal: false, vertical: true)
    .onGeometryChange(for: CGRect.self) {
      $0.frame(in: .global)
    } action: {
      files.saveArea = $0
    }
    .sensoryFeedback(.selection, trigger: files.isOverSaveArea)
  }

  private var saveArea: some View {
    Label {
      VStack(alignment: .leading, spacing: 2) {
        Text("Drop to save on this device").font(.headline)
        Text(verbatim: files.draggedName).font(.subheadline).lineLimit(1).truncationMode(.middle)
      }
    } icon: {
      Image(systemName: "square.and.arrow.down").font(.title2)
    }
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("save-area")
  }

  private func copying(_ transfer: FileDownloads.Transfer) -> some View {
    HStack(spacing: 16) {
      ProgressView(value: transfer.fraction) {
        Text("Copying \(transfer.name)").font(.subheadline).lineLimit(1).truncationMode(.middle)
      }
      Button("Cancel", action: cancel).buttonStyle(.bordered)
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
