import AVFoundation
import RFBRendering

/// Identifies the two test tones without recording or retaining Mac audio.
final class StereoToneDetector {
  private let compressed: AVAudioFormat
  private let pcm: AVAudioFormat
  private let converter: AVAudioConverter
  private var consecutive = 0

  init() throws {
    var description = AudioStreamBasicDescription(
      mSampleRate: 48_000, mFormatID: kAudioFormatMPEG4AAC_ELD_SBR, mFormatFlags: 0,
      mBytesPerPacket: 0, mFramesPerPacket: 480, mBytesPerFrame: 0,
      mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
    guard let compressed = AVAudioFormat(streamDescription: &description),
      let pcm = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
      let converter = AVAudioConverter(from: compressed, to: pcm)
    else { throw CocoaError(.coderInvalidValue) }
    self.compressed = compressed
    self.pcm = pcm
    self.converter = converter
  }

  func matches(_ packet: Data) throws -> Bool {
    let units = try AppleRemoteAudioRTPDepacketizer.parse(packet).accessUnits
    for unit in units {
      guard !unit.isEmpty, unit.count <= 65535,
        let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 2048)
      else { continue }
      let input = AVAudioCompressedBuffer(
        format: compressed, packetCapacity: 1, maximumPacketSize: unit.count)
      unit.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: unit.count)
      input.byteLength = UInt32(unit.count)
      input.packetCount = 1
      input.packetDescriptions?.pointee = AudioStreamPacketDescription(
        mStartOffset: 0, mVariableFramesInPacket: 480, mDataByteSize: UInt32(unit.count))
      let supply = Input(buffer: input)
      var error: NSError?
      _ = converter.convert(to: output, error: &error) { _, status in
        if let buffer = supply.take() {
          status.pointee = .haveData
          return buffer
        }
        status.pointee = .noDataNow
        return nil
      }
      if let error { throw error }
      guard let channels = output.floatChannelData, output.frameLength >= 240 else { continue }
      let count = Int(output.frameLength)
      let left = Self.energy(channels[0], count: count, frequency: 440)
      let right = Self.energy(channels[1], count: count, frequency: 660)
      let separated =
        left > 0.0000001 && right > 0.0000001
        && left > 4 * Self.energy(channels[0], count: count, frequency: 660)
        && right > 4 * Self.energy(channels[1], count: count, frequency: 440)
      consecutive = separated ? consecutive + 1 : 0
      if consecutive >= 4 { return true }
    }
    return false
  }

  private static func energy(_ samples: UnsafePointer<Float>, count: Int, frequency: Double)
    -> Double
  {
    let step = 2 * Double.pi * frequency / 48000
    var real = 0.0
    var imaginary = 0.0
    for i in 0..<count {
      real += Double(samples[i]) * cos(step * Double(i))
      imaginary += Double(samples[i]) * sin(step * Double(i))
    }
    return (real * real + imaginary * imaginary) / Double(count * count)
  }

  /// AVAudioConverter calls its input block synchronously. Consume a packet once.
  private final class Input: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: AVAudioCompressedBuffer?
    init(buffer: AVAudioCompressedBuffer) { self.buffer = buffer }
    func take() -> AVAudioCompressedBuffer? {
      lock.withLock {
        defer { buffer = nil }
        return buffer
      }
    }
  }
}
