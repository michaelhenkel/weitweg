import UIKit
import UniformTypeIdentifiers

/// Passes files dragged from another app on to the place under the finger.
@MainActor
final class FileDropTarget: NSObject, UIDropInteractionDelegate {
  private let session: SessionModel
  private let target: () -> RemotePointerTarget?
  private var files: [DroppedFile] = []

  init(session: SessionModel, target: @escaping () -> RemotePointerTarget?) {
    self.session = session
    self.target = target
  }

  private func point(_ drop: any UIDropSession, _ interaction: UIDropInteraction) -> CGPoint? {
    guard let view = interaction.view else { return nil }
    return target()?.viewport.remotePoint(drop.location(in: view))
  }

  func dropInteraction(_ interaction: UIDropInteraction, canHandle drop: any UIDropSession) -> Bool
  {
    session.profile?.security == .apple && session.status == .connected
      && drop.localDragSession == nil
      && drop.hasItemsConforming(toTypeIdentifiers: [UTType.item.identifier])
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter drop: any UIDropSession) {
    files = drop.items.compactMap { DroppedFile($0.itemProvider) }
    guard let target = target(), let point = point(drop, interaction),
      session.uploads.hover(files.map(\.item), at: point, move: target.hold)
    else {
      files = []
      return
    }
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate drop: any UIDropSession)
    -> UIDropProposal
  {
    guard !files.isEmpty, let point = point(drop, interaction) else {
      return UIDropProposal(operation: .cancel)
    }
    session.uploads.hoverMoved(to: point)
    return UIDropProposal(operation: .copy)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit drop: any UIDropSession) {
    session.uploads.hoverEnded()
    files = []
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd drop: any UIDropSession) {
    session.uploads.hoverEnded()
    files = []
  }

  func dropInteraction(_ interaction: UIDropInteraction, performDrop drop: any UIDropSession) {
    guard let point = point(drop, interaction), !files.isEmpty else { return }
    session.uploads.hoverDropped(at: point) { [files] folder in
      try await UploadSources.load(files, into: folder)
    }
    files = []
  }
}
