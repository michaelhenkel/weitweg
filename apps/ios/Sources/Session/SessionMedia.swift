import Foundation

/// Owns the decoder, feedback handle and tasks for one negotiated media stream.
@MainActor
final class SessionMedia {
  private let output = MacAudioOutput()
  private(set) var player: MacMediaPlayback?
  private(set) var playback: Playback?
  private var images: Task<Void, Never>?
  private var priority: Task<Void, Never>?
  private var mute: Task<Void, Never>?
  private var mixing: Task<Void, Never>?
  #if REMOTE_MEASUREMENT
    private var retiredFrames: UInt64 = 0
    var decodedFrames: UInt64 { retiredFrames + (player?.decodedFrameCount ?? 0) }
  #endif

  func nextEvent(from connection: Connection) async throws -> Event {
    if let player { return try await player.nextControlEvent(from: connection) }
    return try await connection.nextEvent()
  }

  func start(
    width: UInt16, height: UInt16, tiles: UInt32, playback: Playback, muted: Bool,
    installed: (MacMediaPlayback) -> Void, show: @escaping @MainActor (DecodedDesktop) async -> Void
  ) async throws {
    let player = try MacMediaPlayback(muted: muted, route: output)
    self.player = player
    self.playback = playback
    installed(player)
    await player.start(width: width, height: height, tiles: tiles, playback: playback)
    guard self.player === player, !Task.isCancelled else { return }
    images = Task {
      for await image in player.images {
        guard !Task.isCancelled else { return }
        await show(image)
      }
    }
  }

  func prioritizeInput() {
    guard let player else { return }
    playback?.prioritizeInput()
    guard priority == nil else { return }
    priority = Task {
      await player.prioritizeInput()
      if self.player === player { self.priority = nil }
    }
  }

  func setMuted(_ muted: Bool) {
    mute?.cancel()
    guard let player else { return }
    mute = Task { await player.setMuted(muted) }
  }

  /// Opening another app that plays sound must not stop a hidden session.
  func setViewerVisible(_ visible: Bool) {
    // Leaving and returning quickly must end with the latest state.
    mixing = Task.detached { [output, mixing] in
      await mixing?.value
      output.setMixesWithOthers(!visible)
    }
  }

  func preparePictureInPicture() {
    Task.detached { [output] in output.prepare() }
  }

  func stop() {
    #if REMOTE_MEASUREMENT
      retiredFrames += player?.decodedFrameCount ?? 0
    #endif
    images?.cancel()
    images = nil
    priority?.cancel()
    priority = nil
    mute?.cancel()
    mute = nil
    playback = nil
    if let player { Task { await player.stop() } }
    player = nil
  }
}
