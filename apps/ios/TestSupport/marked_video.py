"""Create the 240-frame numbered movie used by the physical display test."""

import argparse
from pathlib import Path
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="New MP4 file")
    parser.add_argument("--input", type=Path, help="Use a movie instead of the motion pattern")
    parser.add_argument(
        "--fps", type=int, choices=(24, 25, 30, 60), default=60,
        help="Source frames per second",
    )
    args = parser.parse_args()
    source = ["-stream_loop", "-1", "-i", str(args.input)] if args.input else [
        "-f", "lavfi", "-i", f"testsrc2=size=1920x1080:rate={args.fps}"
    ]
    filters = [
        f"fps={args.fps}", "scale=1920:1080",
        "drawbox=x=672:y=448:w=576:h=184:c=black:t=fill",
    ]
    for bit in range(8):
        on = f"bitand(n,{1 << bit})"
        for y, condition in [(474, on), (548, f"not({on})")]:
            x = 704 + bit * 64
            filters.append(f"drawbox=x={x}:y={y}:w=48:h=54:c=white:t=fill:enable='{condition}'")
    audio = ["-map", "0:a:0?", "-c:a", "aac", "-ar", "48000", "-ac", "2"]
    subprocess.run(
        ["ffmpeg", "-nostdin", "-v", "error", "-n", *source, "-frames:v", "240",
         "-vf", ",".join(filters), "-map", "0:v:0", *(audio if args.input else ["-an"]),
         "-t", str(240 / args.fps), "-c:v", "libx264", "-crf", "18",
         "-preset", "ultrafast", str(args.output)],
        check=True,
    )


if __name__ == "__main__":
    main()
