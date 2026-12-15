import Metal
import XCTest

@testable import Weitweg

final class RenderSchedulingTests: XCTestCase {
  func testDrawScheduleRedrawsAnUnconfirmedRevisionAfterItsTargetedRefresh() {
    var drawing = DrawSchedule()
    XCTAssertFalse(drawing.hasWork)
    XCTAssertFalse(drawing.isDue(at: 0))
    drawing.request(queuedAt: 1)
    XCTAssertTrue(drawing.isDue(at: 1))
    drawing.submit(revision: 7, expected: 2)
    XCTAssertTrue(drawing.inFlight)
    XCTAssertTrue(drawing.hasWork)
    XCTAssertFalse(drawing.isDue(at: 1.5))
    XCTAssertTrue(drawing.isDue(at: 2))
    drawing.complete(success: true)
    XCTAssertFalse(drawing.inFlight)
    XCTAssertFalse(drawing.confirm(revision: 6))
    XCTAssertTrue(drawing.hasWork)
    XCTAssertTrue(drawing.confirm(revision: 7))
    XCTAssertFalse(drawing.hasWork)
    XCTAssertFalse(drawing.isDue(at: 3))
    XCTAssertEqual(drawing.queuedAt, 1)
  }

  func testDrawScheduleRetriesAFailedDrawAndIgnoresReportsFromAnEarlierSurface() {
    var drawing = DrawSchedule()
    drawing.request(queuedAt: 4)
    drawing.submit(revision: 8, expected: nil)
    XCTAssertFalse(drawing.hasWork)
    drawing.complete(success: false)
    XCTAssertTrue(drawing.isDue(at: 4))
    XCTAssertEqual(drawing.queuedAt, 4)
    drawing.submit(revision: 9, expected: 6)
    let generation = drawing.generation
    drawing.startGeneration()
    XCTAssertNotEqual(drawing.generation, generation)
    XCTAssertFalse(drawing.hasWork)
    XCTAssertFalse(drawing.confirm(revision: 9))
    XCTAssertTrue(drawing.inFlight)
  }

  @MainActor
  func testVideoQueueReusesTheOldestPictureWhenFullAndKeepsTheNewestForInput() throws {
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    var video = VideoPictureQueue()
    let first = try video.texture(width: 8, height: 4, device: device)
    video.enqueue(picture(first, received: 1), sourcePeriod: nil, interactiveUntil: 0)
    let second = try video.texture(width: 8, height: 4, device: device)
    XCTAssertFalse(second === first)
    video.enqueue(picture(second, received: 1.01), sourcePeriod: nil, interactiveUntil: 0)
    XCTAssertEqual(video.count, 2)
    video.matchSize(width: 8, height: 4, displayed: nil)
    XCTAssertEqual(video.count, 2)
    let third = try video.texture(width: 8, height: 4, device: device)
    XCTAssertTrue(third === first)
    XCTAssertEqual(video.count, 1)
    video.enqueue(picture(third, received: 1.02), sourcePeriod: nil, interactiveUntil: 0)
    XCTAssertTrue(video.isActive(at: 1.1))
    XCTAssertFalse(video.isActive(at: 1.13))
    video.prioritizeInput(until: 2)
    XCTAssertEqual(video.count, 1)
    XCTAssertTrue(video.isActive(at: 1.9))
    XCTAssertFalse(video.isActive(at: 2))
    let shown = try XCTUnwrap(video.next(at: 1.1, now: 1.05))
    XCTAssertTrue(shown.picture.texture === third)
    XCTAssertFalse(shown.startsMode)
    XCTAssertTrue(video.isEmpty)
    let recycled = try video.texture(width: 8, height: 4, device: device)
    XCTAssertTrue(recycled === second)
  }

  @MainActor
  func testVideoQueueMarksTheFirstPictureOfANewModeAndRecyclesOnlyMatchingVideoTextures()
    throws
  {
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    var video = VideoPictureQueue()
    let old = try video.texture(width: 8, height: 4, device: device)
    video.enqueue(picture(old, received: 1), sourcePeriod: nil, interactiveUntil: 0)
    video.awaitNewMode()
    XCTAssertTrue(video.isEmpty)
    XCTAssertNil(video.next(at: 1, now: 1))
    XCTAssertTrue(video.awaitingNewMode)
    let current = try video.texture(width: 8, height: 4, device: device)
    XCTAssertFalse(current === old)
    video.enqueue(picture(current, received: 2), sourcePeriod: nil, interactiveUntil: 0)
    let shown = try XCTUnwrap(video.next(at: 2, now: 2))
    XCTAssertTrue(shown.startsMode)
    XCTAssertFalse(video.awaitingNewMode)

    let wide = try video.texture(width: 16, height: 4, device: device)
    let framebuffer = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: 8, height: 4, mipmapped: false)
    framebuffer.usage = [.shaderRead, .renderTarget]
    video.recycle(old, replacedBy: current)
    video.recycle(wide, replacedBy: current)
    video.recycle(try XCTUnwrap(device.makeTexture(descriptor: framebuffer)), replacedBy: current)
    let reused = try video.texture(width: 8, height: 4, device: device)
    XCTAssertTrue(reused === old)
    let allocated = try video.texture(width: 8, height: 4, device: device)
    XCTAssertTrue(allocated.usage.contains(.shaderWrite))
    XCTAssertEqual(allocated.width, 8)

    video.recycle(old, replacedBy: current)
    video.matchSize(width: 16, height: 4, displayed: current)
    let resized = try video.texture(width: 16, height: 4, device: device)
    XCTAssertFalse(resized === old)
    XCTAssertEqual(resized.width, 16)
  }

  private func picture(_ texture: any MTLTexture, received: TimeInterval) -> VideoPicture {
    VideoPicture(
      texture: texture, received: received, desktopSize: CGSize(width: 8, height: 4),
      playback: nil)
  }
}
