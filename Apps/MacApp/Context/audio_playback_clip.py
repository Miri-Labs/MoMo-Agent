"""Small, independently decodable previews for interactive phone playback."""
import io
import math
from fractions import Fraction

MAX_CLIP_SECONDS = 8


def playback_clip(path, start_us, end_us):
    import av

    if not 0 <= start_us < end_us <= 86_400_000_000 or end_us - start_us > MAX_CLIP_SECONDS * 1_000_000 + 1:
        raise ValueError('Invalid audio clip interval')
    with av.open(str(path)) as source:
        stream = source.streams.audio[0]
        rate = stream.codec_context.sample_rate
        first = round(start_us * rate / 1_000_000)
        last = max(first + 1, round(end_us * rate / 1_000_000))
        origin = stream.start_time or 0
        # Seek slightly early so codecs can decode their leading dependency frames.
        seek = max(0, math.floor((start_us / 1_000_000 - 1) / stream.time_base))
        source.seek(origin + seek, stream=stream)
        pcm = bytearray()
        converter = av.AudioResampler(format='s16', layout='mono', rate=rate)
        for frame in source.decode(stream):
            base = round((frame.pts * frame.time_base - origin * stream.time_base) * rate)
            if base >= last:
                break
            for mono in converter.resample(frame):
                lo, hi = max(0, first - base), min(mono.samples, last - base)
                if hi > lo:
                    pcm.extend(bytes(mono.planes[0])[lo * 2:hi * 2])
        if not pcm:
            raise ValueError('Empty audio clip')
    out = io.BytesIO()
    with av.open(out, mode='w', format='mp4', options={'movie_timescale': str(rate)}) as output:
        encoder = output.add_stream('aac', rate=16000)
        encoder.layout = 'mono'
        encoder.bit_rate = 24000
        audio = av.AudioFrame(format='s16', layout='mono', samples=len(pcm) // 2)
        audio.pts = 0
        audio.time_base = Fraction(1, rate)
        audio.sample_rate = rate
        audio.planes[0].update(bytes(pcm))
        for packet in encoder.encode(audio):
            output.mux(packet)
        for packet in encoder.encode(None):
            output.mux(packet)
    return out.getvalue()
