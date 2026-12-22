"""Play raw 16-bit mono PCM from stdin on this Mac's default output (listening tests only).

  some-producer | python play_pcm.py --rate 24000

Ends when stdin closes and the queued audio has played. Killing the process stops the
sound at once, which is how `PlayerSink.stop` implements barge-in.
"""
from __future__ import annotations

import argparse
import sys

import sounddevice

BLOCK_BYTES = 2048


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--rate", type=int, required=True)
    args = parser.parse_args()
    held = b""
    with sounddevice.RawOutputStream(samplerate=args.rate, channels=1, dtype="int16") as stream:
        while data := sys.stdin.buffer.read1(BLOCK_BYTES):
            data = held + data
            usable = len(data) - len(data) % 2  # a sample may be split across reads
            held = data[usable:]
            if usable:
                stream.write(data[:usable])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
