"""Measure a paced 1080p ZRLE video stream through the iOS client's Metal draw."""

import argparse
import concurrent.futures
import math
import os
from pathlib import Path
import re
import selectors
import socket
import ssl
import statistics
import struct
import subprocess
import tempfile
import time
import zlib

WIDTH, HEIGHT, RATE = 1920, 1080, 60
ROOT = Path(__file__).resolve().parents[3]


def encode_clip(video, frame_count, recording):
    source = ["-stream_loop", "-1", "-i", str(video)] if video else [
        "-f", "lavfi", "-i", f"testsrc2=size={WIDTH}x{HEIGHT}:rate={RATE}"
    ]
    command = ["ffmpeg", "-nostdin", "-v", "error", *source, "-vf",
               f"fps={RATE},scale={WIDTH}:{HEIGHT}", "-frames:v", str(frame_count),
               "-pix_fmt", "bgr24", "-f", "rawvideo", "pipe:1"]
    # The loop ends at a full-flush boundary. Each replay starts a fresh
    # dictionary inside the connection's single continuous zlib stream.
    compressor = zlib.compressobj(1, wbits=-15)
    with subprocess.Popen(command, stdout=subprocess.PIPE) as decoder:
        try:
            for index in range(frame_count):
                pixels = memoryview(decoder.stdout.read(WIDTH * HEIGHT * 3))
                if len(pixels) != WIDTH * HEIGHT * 3:
                    raise ValueError("Video decoder stopped before the end of the clip")
                tiles = bytearray()
                for top in range(0, HEIGHT, 64):
                    for left in range(0, WIDTH, 64):
                        tiles.append(0)
                        row_bytes = min(64, WIDTH - left) * 3
                        for row in range(top, min(top + 64, HEIGHT)):
                            start = (row * WIDTH + left) * 3
                            tiles.extend(pixels[start:start + row_bytes])
                flush = zlib.Z_FULL_FLUSH if index + 1 == frame_count else zlib.Z_SYNC_FLUSH
                body = compressor.compress(tiles) + compressor.flush(flush)
                recording.write(struct.pack(">I", len(body)))
                recording.write(body)
        finally:
            decoder.stdout.close()
        if decoder.wait():
            raise ValueError("FFmpeg could not decode the video")


def receive(connection, count):
    result = bytearray()
    while len(result) < count:
        chunk = connection.recv(count - len(result))
        if not chunk:
            raise EOFError("Client closed the replay connection")
        result.extend(chunk)
    return bytes(result)


def handshake(connection):
    banner = b"RFB 003.008\n"
    connection.sendall(banner)
    if receive(connection, len(banner)) != banner:
        raise ValueError("Unexpected RFB version")
    connection.sendall(bytes([1, 1]))
    if receive(connection, 1) != bytes([1]):
        raise ValueError("Client declined the TLS fixture")
    connection.sendall(bytes(4))
    receive(connection, 1)
    name = b"Video replay"
    connection.sendall(struct.pack(">HHBBBBHHHBBB3xI", WIDTH, HEIGHT, 32, 24, 0, 1,
                                   255, 255, 255, 16, 8, 0, len(name)) + name)
    if receive(connection, 20)[0] != 0:
        raise ValueError("Expected SetPixelFormat")
    message, _, count = struct.unpack(">BBH", receive(connection, 4))
    if message != 2 or 16 not in struct.unpack(f">{count}i", receive(connection, count * 4)):
        raise ValueError("Client did not negotiate ZRLE")


def serve(listener, cancelled, tls, recording, frame_count, loops):
    with selectors.DefaultSelector() as ready:
        ready.register(listener, selectors.EVENT_READ)
        ready.register(cancelled, selectors.EVENT_READ)
        events = ready.select(timeout=60)
        if not events or any(key.fileobj is cancelled for key, _ in events):
            raise TimeoutError("Replay client did not connect")
    with listener.accept()[0] as sock:
        sock.settimeout(20)
        with tls.wrap_socket(sock, server_side=True) as connection:
            return send_clip(connection, recording, frame_count, loops)


def host_uptime():
    # QuartzCore timestamps use Mach absolute time. Older macOS Python builds
    # subtract a process-specific origin from time.monotonic().
    return time.clock_gettime(time.CLOCK_UPTIME_RAW)


def send_clip(connection, recording, frame_count, loops):
    sent = []
    connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    connection.settimeout(20)
    handshake(connection)
    for index in range(frame_count * loops):
        if receive(connection, 10)[0] != 3:
            raise ValueError("Expected a framebuffer request")
        if index % frame_count == 0:
            recording.seek(0)
        length = int.from_bytes(recording.read(4), "big")
        body = recording.read(length)
        if index == 0:
            body = b"\x78\x01" + body
            start = host_uptime()
            epoch = start
        packet = struct.pack(">BBHHHHHiI", 0, 0, 1, 0, 0, WIDTH, HEIGHT, 16, len(body)) + body
        delay = start + index / RATE - host_uptime()
        if delay > 0:
            time.sleep(delay)
        sent.append(host_uptime())
        connection.sendall(packet)
    # Keep the last framebuffer visible until the test observes its draw.
    while connection.recv(4096):
        pass
    return sent, epoch


def distribute(label, values):
    if not values:
        print(f"{label}: no samples")
        return
    ordered = sorted(values)
    print(f"{label}: median {statistics.median(ordered):.2f} ms, "
          f"p95 {ordered[math.ceil(len(ordered) * 0.95) - 1]:.2f} ms")


def replay(args, directory, recording):
    certificate = directory / "leaf.pem"
    key = directory / "key.pem"
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                    "-keyout", str(key), "-out", str(certificate), "-days", "1",
                    "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                    "-addext", "basicConstraints=critical,CA:FALSE"], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(certificate, key)
    build = ["xcodebuild", "-project", "apps/ios/Weitweg.xcodeproj", "-scheme", "Weitweg",
             "-configuration", "Measurement", "-destination", f"platform=iOS Simulator,id={args.device}",
             "-derivedDataPath", "build/DerivedData", "COMPILER_INDEX_STORE_ENABLE=NO",
             "-parallel-testing-enabled", "NO", "-only-testing:WeitwegTests/VideoReplayTests"]
    subprocess.run([*build, "build-for-testing"], cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
    cancel_read, cancel_write = socket.socketpair()
    with cancel_read, cancel_write, socket.socket() as listener, concurrent.futures.ThreadPoolExecutor(max_workers=1) as worker:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        listener.settimeout(60)
        server = worker.submit(serve, listener, cancel_read, tls, recording, args.frames, args.loops)
        environment = dict(os.environ,
                           TEST_RUNNER_REMOTE_VIDEO_PORT=str(listener.getsockname()[1]),
                           TEST_RUNNER_REMOTE_VIDEO_CA=certificate.read_text(),
                           TEST_RUNNER_REMOTE_VIDEO_FRAMES=str(args.frames * args.loops))
        try:
            result = subprocess.run([*build, "test-without-building"], cwd=ROOT, env=environment,
                                    capture_output=True, text=True)
            if result.returncode:
                raise RuntimeError(f"xcodebuild test-without-building exited with {result.returncode}")
        finally:
            cancel_write.shutdown(socket.SHUT_WR)
        sent, epoch = server.result()
    samples = [(int(n) - 1, float(draw), float(received)) for n, draw, received in
               re.findall(r"^VIDEO_DRAW (\d+) ([\d.]+) ([\d.]+)$", result.stdout, re.MULTILINE)]
    if not samples or samples[-1][0] + 1 != len(sent):
        raise ValueError("Missing final GPU completion")
    finished = host_uptime()
    if any(not sent[i] <= received <= draw <= finished for i, draw, received in samples):
        raise ValueError("Server, decoder and GPU timestamps must share the host uptime clock")
    elapsed = samples[-1][1] - epoch
    print(f"GPU completed {len(samples)}/{len(sent)} distinct frames in {elapsed:.2f} s "
          f"({len(samples) / elapsed:.2f} fps)")
    distribute("Decoded frame available in Swift to GPU draw", [(d - r) * 1000 for _, d, r in samples])
    distribute("Server send to GPU draw", [(d - sent[i]) * 1000 for i, d, _ in samples])
    distribute("Scheduled source frame to GPU draw", [(d - (epoch + i / RATE)) * 1000 for i, d, _ in samples])
    distribute("Time between distinct draws", [(b[1] - a[1]) * 1000 for a, b in zip(samples, samples[1:])])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True, help="Booted iOS simulator UUID")
    parser.add_argument("--video", type=Path, help="Input movie (default: FFmpeg motion test pattern)")
    parser.add_argument("--frames", type=int, default=240, help="Distinct source frames per loop")
    parser.add_argument("--loops", type=int, default=6, help="Number of clip replays")
    args = parser.parse_args()
    if not (2 <= args.frames <= 600 and 1 <= args.loops and args.frames * args.loops <= 3600):
        parser.error("Use 2–600 frames per clip and at most 3600 frames total")
    with tempfile.TemporaryDirectory() as name, tempfile.TemporaryFile() as recording:
        encode_clip(args.video, args.frames, recording)
        print(f"ZRLE payload: {recording.tell() * 8 * RATE / args.frames / 1e6:.1f} Mbps")
        replay(args, Path(name), recording)


if __name__ == "__main__":
    main()
