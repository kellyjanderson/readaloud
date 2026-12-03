#!/usr/bin/env python3
"""Local codec comparison for C01. All generated files live in a temporary directory."""

import argparse
from contextlib import ExitStack
from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import re
import statistics
import struct
import subprocess
import sys
import tempfile
import time
import wave


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
RATE = 24_000
FRAME_BYTES = 2
COMMON_TAGS = {"title": "C01 codec comparison", "artist": "Read Aloud fixture"}
PRIVATE_TAG = {"readaloud_probe": "book-relative-v1"}
FIXTURE_META = {"namespace": "readaloud.codec-comparison.v1", **COMMON_TAGS}
FFMPEG = ["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error"]
ENV = {**os.environ, "LC_ALL": "C", "PYTHONDONTWRITEBYTECODE": "1"}


def run(*args):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, env=ENV).stdout


def require(condition, message):
    if not condition:
        raise ValueError(message)


def make_fixture(path):
    voices = []
    for name in ("ava", "david"):
        with wave.open(str(ROOT / "assets" / "voice_library" / f"{name}.wav"), "rb") as voice:
            require((voice.getframerate(), voice.getnchannels(), voice.getsampwidth())
                    == (RATE, 1, FRAME_BYTES), f"unexpected source format for {name}")
            voices.append(voice.readframes(voice.getnframes()))
    silence = bytes(3333 * FRAME_BYTES)
    sentinels = struct.pack("<8h", -32768, 32767, -1, 0, 1, -123, 456, 0)
    pcm = sentinels + (voices[0] + silence + voices[1] + sentinels) * 6
    with wave.open(str(path), "wb") as output:
        output.setparams((1, FRAME_BYTES, RATE, 0, "NONE", "not compressed"))
        output.writeframes(pcm)
    return pcm


def packet_rows(m4a):
    document = json.loads(run(
        "ffprobe", "-v", "error", "-select_streams", "a:0", "-show_packets", "-show_data",
        "-show_entries", "stream=extradata,time_base:packet=pts,duration,pos,size", "-of",
        "json", m4a,
    ))
    stream, = document["streams"]
    require(stream["time_base"] == f"1/{RATE}", "ALAC packet timestamps are not PCM frames")
    hex_rows = [line.split(":", 1)[1].strip().split("  ", 1)[0]
                for line in stream["extradata"].splitlines() if line]
    cookie = bytes.fromhex(" ".join(hex_rows))
    require(len(cookie) == 36 and cookie[4:8] == b"alac", "invalid ALAC cookie")
    return document["packets"], cookie


def nar_modules(source, work):
    # Set this before importing the external reference modules in this process.
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(source / "src" / "macos" / "server"))
    import alac_decoder
    import audio_protocol
    import naralac

    # The reference default builds beside its C source. Redirect every output.
    alac_decoder.BUILD_DIR = work
    alac_decoder.LIBRARY = work / "libnar_alac_decoder.dylib"
    return alac_decoder, audio_protocol, naralac


def make_nar(paths, rows, cookie, m4a, total, protocol, nar):
    # The regular v2.1 writer needs a segment UTC window. Use the actual
    # fixture-generation instant, with unavailable packet capture fields.
    start_utc = time.time_ns()
    with m4a.open("rb") as payloads:
        for path, with_extensions in paths:
            writer = nar.NaralacV2SegmentWriter(
                path, node_name="c01-fixture", segment_start_time_ns=start_utc,
                segment_seconds=total / RATE, writer_name="readaloud-c01-fixture",
                writer_version="1", recording_time_zone="UTC",
            )
            first = 0
            for sequence, row in enumerate(rows):
                position, count = int(row["pos"]), int(row["duration"])
                require(int(row["pts"]) == first, "discontinuous ALAC packets")
                payloads.seek(position)
                payload = payloads.read(int(row["size"]))
                require(len(payload) == int(row["size"]), "short ALAC packet")
                packet = protocol.AudioPacket(
                    "c01-fixture", protocol.Codec.ALAC, sequence, first, RATE, count, 1,
                    16, cookie, payload, 0, 0, 0,
                )
                writer.write_packet(packet)
                if sequence == 0 and with_extensions:
                    writer._write_json_chunk(b"META", FIXTURE_META, flags=3)
                    writer._write_chunk(b"XRA0", b"opaque optional bytes", flags=1)
                first += count
            writer.close()
            require(first == total, "ALAC packet accounting differs from fixture")


def read_nar(source, path, start, count):
    decoder_module, _, nar = nar_modules(source, path.parent)
    limits = nar.NaralacReadLimits(max_chunk_bytes=2**20, max_packets=10_000,
                                   max_frames=10_000 * 4096)
    archive = nar.scan_naralac(path, limits=limits, strict=True)
    require(archive.finalized, "NARALAC reference scan did not find a finalized archive")
    end = start + count
    next_frame = start
    with ExitStack() as stack:
        decoder = None
        packet_count = None
        for packet in archive.packets:
            packet_end = packet.sample_index + packet.sample_count
            if packet_end <= start:
                continue
            if packet.sample_index >= end:
                break
            lower = max(packet.sample_index, start)
            upper = min(packet_end, end)
            require(lower == next_frame, "NARALAC reference packets are discontinuous")
            if packet.sample_count != packet_count:
                if decoder is not None:
                    decoder.close()
                decoder = stack.enter_context(decoder_module.AlacDecoder(packet))
                packet_count = packet.sample_count
            pcm = decoder.decode(packet)
            require(len(pcm) == packet.sample_count * FRAME_BYTES, "short decoded NARALAC packet")
            left = (lower - packet.sample_index) * FRAME_BYTES
            right = (upper - packet.sample_index) * FRAME_BYTES
            sys.stdout.buffer.write(pcm[left:right])
            sys.stdout.buffer.flush()
            next_frame = upper
    require(next_frame == end, "short NARALAC decode")


def nar_optional_meta(path, nar):
    extracted = []
    with path.open("rb") as archive:
        require(archive.read(9) == nar.NARALAC_V2_MAGIC, "unexpected NARALAC magic")
        while header := archive.read(nar.NARALAC_CHUNK.size):
            name, flags, header_bytes, count = nar.NARALAC_CHUNK.unpack(header)
            require(header_bytes == nar.NARALAC_CHUNK.size, "unexpected chunk header size")
            if name == b"META":
                require(flags & 1 and count <= 2**20, "META is not bounded and skippable")
                extracted.append(json.loads(archive.read(count)))
            else:
                archive.seek(count, os.SEEK_CUR)
    return extracted


def elapsed_row(command, expected):
    with tempfile.TemporaryFile() as error:
        start = time.perf_counter()
        with subprocess.Popen(["/usr/bin/time", "-lp", *command], stdout=subprocess.PIPE,
                              stderr=error, env=ENV) as process:
            initial = process.stdout.read(FRAME_BYTES)
            first_ms = (time.perf_counter() - start) * 1000
            offset = len(initial)
            exact = initial == expected[:offset]
            while chunk := process.stdout.read(64 * 1024):
                exact &= chunk == expected[offset:offset + len(chunk)]
                offset += len(chunk)
            status = process.wait()
        wall_ms = (time.perf_counter() - start) * 1000
        error.seek(0)
        log = error.read().decode(errors="replace")
    require(status == 0, f"command failed ({status}): {command}\n{log}")
    usage = {}
    for key, value in re.findall(r"^(user|sys)\s+(\S+)$", log, flags=re.M):
        usage[f"{key}_ms"] = float(value) * 1000
    rss = re.search(r"^\s*(\d+)\s+maximum resident set size", log, flags=re.M)
    require(rss and len(usage) == 2, f"could not read macOS process accounting: {log}")
    return {"exact": exact and offset == len(expected), "first_ms": first_ms,
            "wall_ms": wall_ms, "rss_bytes": int(rss[1]), **usage}


def measure(command, expected, iterations):
    rows = [elapsed_row(command, expected) for _ in range(iterations)]
    return {"exact": all(row["exact"] for row in rows), "iterations": iterations,
            **{key: round(statistics.median(row[key] for row in rows), 3)
               for key in ("first_ms", "wall_ms", "user_ms", "sys_ms", "rss_bytes")}}


def compile_apple(work):
    results = {}
    for sdk, target in (("macosx", "arm64-apple-macos14"),
                        ("iphoneos", "arm64-apple-ios16"),
                        ("iphonesimulator", "arm64-apple-ios16-simulator")):
        binary = work / f"decode-{sdk}"
        run("xcrun", "--sdk", sdk, "clang", "-target", target, "-Os", "-Wall", "-Wextra",
            "-Werror", HERE / "apple_decode.c", "-framework", "AudioToolbox", "-framework",
            "CoreFoundation", "-o", binary)
        results[sdk] = {
            "target": target, "bytes": binary.stat().st_size,
            "format": run("file", "-b", binary).decode().strip(),
            "linkage": run("otool", "-L", binary).decode().splitlines()[1:],
        }
    return work / "decode-macosx", results


def ffmpeg_decode(path, start, count):
    seek = ["-ss", f"{start / RATE:.9f}"] if start else []
    trim = ["-af", f"atrim=end_sample={count}"] if count else []
    return [*FFMPEG, *seek, "-threads", "1", "-i", path, *trim, "-f", "s16le",
            "-c:a", "pcm_s16le", "pipe:1"]


def probe_stream(path, pcm, iterations):
    # Only the first quarter of the file exists on a non-seekable stdin pipe.
    prefix = path.read_bytes()[:path.stat().st_size // 4]
    command = [*FFMPEG, "-probesize", "32768", "-analyzeduration", "0", "-i", "pipe:0",
               "-af", f"atrim=end_sample={RATE}", "-t", "1", "-f", "s16le", "pipe:1"]
    elapsed = []
    for _ in range(iterations):
        start = time.perf_counter()
        result = subprocess.run(command, input=prefix, capture_output=True, env=ENV)
        elapsed.append((time.perf_counter() - start) * 1000)
        require(result.returncode == 0 and result.stdout == pcm[:RATE * FRAME_BYTES],
                f"{path.suffix} did not stream exact opening PCM from a pipe: {result.stderr!r}")
    return {"prefix_bytes": len(prefix), "output_frames": RATE,
            "wall_ms": round(statistics.median(elapsed), 3), "iterations": iterations}


def tags(path):
    response = json.loads(run("ffprobe", "-v", "error", "-show_entries", "format_tags",
                              "-of", "json", path))
    return {key.lower(): value for key, value in response["format"]["tags"].items()}


def dylib_info(path):
    return {"name": path.name, "bytes": path.stat().st_size,
            "format": run("file", "-b", path.resolve()).decode().strip(),
            "linkage": run("otool", "-L", path).decode().splitlines()[2:]}


def benchmark(source, work, iterations):
    wav, flac, alac, nar_path, nar_plain = [work / f"fixture.{suffix}" for suffix in (
        "wav", "flac", "m4a", "naralac", "plain.naralac",
    )]
    pcm = make_fixture(wav)
    total = len(pcm) // FRAME_BYTES
    run("flac", "--silent", "--verify", "-5", "--no-padding", "--seekpoint=1s",
        *(f"--tag={key.upper()}={value}" for key, value in (COMMON_TAGS | PRIVATE_TAG).items()),
        "-o", flac, wav)
    run(*FFMPEG, "-i", wav, "-c:a", "alac", "-movflags", "+faststart",
        *(part for key, value in (COMMON_TAGS | PRIVATE_TAG).items()
          for part in ("-metadata", f"{key}={value}")), alac)
    rows, cookie = packet_rows(alac)
    decoder, protocol, nar = nar_modules(source, work)
    make_nar([(nar_path, True), (nar_plain, False)], rows, cookie, alac, total, protocol, nar)
    nar_lib = decoder.build_native_decoder()
    require(nar_optional_meta(nar_path, nar) == [FIXTURE_META], "NARALAC tags did not survive")
    require(nar_optional_meta(nar_plain, nar) == [], "plain NARALAC unexpectedly has tags")
    flac_tags, alac_tags = tags(flac), tags(alac)
    for written, observed in ((COMMON_TAGS | PRIVATE_TAG, flac_tags), (COMMON_TAGS, alac_tags)):
        require(all(observed.get(key) == value for key, value in written.items()),
                f"expected metadata did not survive: {observed}")
    prefix = work / "prefix.naralac"
    prefix.write_bytes(nar_path.read_bytes()[:nar_path.stat().st_size // 4])
    try:
        partial = nar.scan_naralac(prefix, strict=True)
    except nar.NaralacError:
        partial = None
    require(partial is None or not partial.finalized, "partial NARALAC claimed final integrity")

    apple, builds = compile_apple(work)
    nar_read = [sys.executable, "-B", HERE / "compare.py", "--nar-read", source]
    plain_pcm = run(*nar_read, nar_plain, "0", str(total))
    require(plain_pcm == pcm, "NARALAC with absent META did not decode exactly")
    pipelines = {
        "flac_apple": lambda start, count: [apple, flac, str(start), str(count)],
        "alac_apple": lambda start, count: [apple, alac, str(start), str(count)],
        "flac_ffmpeg": lambda start, count: ffmpeg_decode(flac, start, count if start else 0),
        "alac_ffmpeg": lambda start, count: ffmpeg_decode(alac, start, count if start else 0),
        "naralac_reference": lambda start, count: [*nar_read, nar_path, str(start), str(count)],
    }
    windows = {"full": (0, total), "near_start": (1, 1001), "packet_boundary": (4095, 1001),
               "middle": (total // 2 + 137, 1001), "eof": (total - 1001, 1001)}
    measures = {}
    for name, command_for in pipelines.items():
        measures[name] = {}
        for label, (start, count) in windows.items():
            command = command_for(start, count)
            expected = pcm[start * FRAME_BYTES:(start + count) * FRAME_BYTES]
            measures[name][label] = measure(command, expected, iterations)
    require(all(measures[name]["full"]["exact"] for name in measures), "full decode mismatch")
    require(all(row["exact"] for name in ("flac_ffmpeg", "alac_ffmpeg", "naralac_reference")
                for row in measures[name].values()), "reference window decode mismatch")
    library_paths = {
        name: Path(run("pkg-config", "--variable=libdir", name).decode().strip()) / f"{library}.dylib"
        for name, library in (("flac", "libFLAC"), ("libavcodec", "libavcodec"),
                              ("libavutil", "libavutil"))
    }
    return {
        "fixture": {"pcm_sha256": hashlib.sha256(pcm).hexdigest(), "frames": total,
                    "rate": RATE, "bytes": len(pcm), "alac_packets": len(rows)},
        "file_bytes": {path.name: path.stat().st_size for path in (wav, flac, alac, nar_path, nar_plain)},
        "metadata": {"flac": flac_tags, "alac": alac_tags, "naralac_optional_meta": FIXTURE_META,
                     "naralac_without_meta_exact": True, "naralac_unknown_optional_present": True},
        "nonseekable_prefix": {"flac": probe_stream(flac, pcm, iterations),
                               "alac": probe_stream(alac, pcm, iterations),
                               "naralac_finalized_prefix": False},
        "window_frames": windows, "decodes": measures, "native_builds": builds,
        "library_bytes": {name: dylib_info(path) for name, path in (library_paths | {"nar_shim": nar_lib}).items()},
        "tools": {"python": sys.version.split()[0], "macos": run("sw_vers", "-productVersion").decode().strip(),
                  "hardware": run("sysctl", "-n", "machdep.cpu.brand_string").decode().strip(),
                  "ffmpeg": run("ffmpeg", "-version").decode().splitlines()[0],
                  "flac": run("flac", "--version").decode().strip(),
                  "xcode": run("xcodebuild", "-version").decode().splitlines(),
                  "nar_revision": run("git", "-C", source, "rev-parse", "HEAD").decode().strip()},
    }


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--nar-read":
        source, path, start, count = sys.argv[2:]
        read_nar(Path(source), Path(path), int(start), int(count))
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--nar-source", type=Path, required=True,
                        help="read-only Network Audio Router checkout")
    parser.add_argument("--iterations", type=int, default=5)
    args = parser.parse_args()
    if not 1 <= args.iterations <= 50:
        parser.error("iterations must be between 1 and 50")
    with tempfile.TemporaryDirectory(prefix="readaloud-c01-") as temp:
        result = benchmark(args.nar_source.resolve(strict=True), Path(temp), args.iterations)
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
