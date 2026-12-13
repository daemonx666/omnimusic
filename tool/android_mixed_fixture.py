"""Build or verify the Android mixed-library fixture, without touching a device.

Run tool/mixed_library.dart first. Only its known filenames and the three
bundled songs are read. The original fixture and existing outputs stay intact.
"""

import argparse
import concurrent.futures
import hashlib
import io
import os
from pathlib import Path
import subprocess
import tarfile
import wave


STUDIO = ("dawn", "tide", "tram")
FORMATS = dict(mp3="mp3", flac="flac", aac="m4a", alac="m4a",
               vorbis="ogg", opus="opus", adts="aac", pcm="wav")
TRACKS = 5000
SIDECARS = 1247


def entries():
    for index in range(625):
        for codec, extension in FORMATS.items():
            # Replace the last three untagged clips with the full-length
            # bundled songs. Search for "Sessions" to find the repeat queue.
            if codec == "pcm" and index >= 622:
                continue
            name = f"Studio {index // 5}/Omni · 重庆銀行 · {codec} {index:03d}"
            yield f"{name}.{extension}"
            if extension in ("wav", "aac"):
                yield f"{name}.lrc"
    for song in STUDIO:
        yield f"Studio-{song}.mp3"


def audio_bytes(root, name):
    if name.startswith("Studio-"):
        return (Path("assets/studio") / name[7:]).read_bytes()
    path = root / name
    if path.parent.is_symlink() or path.is_symlink() or not path.is_file():
        raise ValueError(f"Unexpected fixture path {name}")
    if path.suffix not in (".wav", ".aac"):
        return path.read_bytes()
    # ADTS and PCM have external lyrics, so varying metadata alone does
    # not give them different audio-file digests. Vary the source segment.
    index = int(path.stem[-3:])
    offset = 0.14 + (index // 3) * 0.085 + (0.025 if path.suffix == ".wav" else 0)
    duration = 1.0 + (index % 10) * 0.1
    song = STUDIO[index % len(STUDIO)]
    args = [
        os.environ.get("OMNI_FFMPEG", "ffmpeg"), "-nostdin", "-threads", "1",
        "-v", "error", "-xerror", "-ss", str(round(offset, 3)),
        "-i", f"assets/studio/{song}.mp3", "-t", str(round(duration, 1)),
        "-filter_threads", "1", "-map", "0:a:0", "-map_metadata", "-1",
        "-ac", "1", "-ar", "44100", "-threads", "1",
    ]
    if path.suffix == ".aac":
        args += ["-c:a", "aac", "-b:a", "96k", "-f", "adts", "pipe:1"]
        return subprocess.check_output(args, timeout=30)
    args += ["-c:a", "pcm_s16le", "-f", "s16le", "pipe:1"]
    raw = subprocess.check_output(args, timeout=30)
    result = io.BytesIO()
    with wave.open(result, "wb") as wav:
        wav.setparams((1, 2, 44100, 0, "NONE", "not compressed"))
        wav.writeframes(raw)
    return result.getvalue()


def build(root, archive):
    names = sorted(name for name in entries() if "/" in name)
    names.extend(f"Studio-{name}.mp3" for name in STUDIO)
    with tarfile.open(archive, mode="x", format=tarfile.USTAR_FORMAT, encoding="utf-8") as tar:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as workers:
            for index in range(0, len(names), 32):
                group = names[index:index + 32]
                blobs = workers.map(lambda name: audio_bytes(root, name), group)
                for name, data in zip(group, blobs):
                    info = tarfile.TarInfo(name)
                    info.size = len(data)
                    # Stable test timestamp for MediaStore change tracking.
                    info.mtime = 1797096000
                    info.mode = 0o644
                    tar.addfile(info, io.BytesIO(data))


def check(archive):
    remaining = set(entries())
    hashes = set()
    lyrics = total = 0
    # Never extract paths from a supplied archive on the host.
    with tarfile.open(archive, "r:", encoding="utf-8") as tar:
        for item in tar:
            if (not item.isfile() or item.name not in remaining or
                    not 0 < item.size <= 2 * 1024 * 1024):
                raise ValueError("Unknown, missing or invalid fixture entry")
            remaining.remove(item.name)
            with tar.extractfile(item) as stream:
                data = stream.read()
            total += len(data)
            if item.name.endswith(".lrc"):
                if "[00:00.10]" not in data.decode("utf-8"):
                    raise ValueError("Invalid sidecar")
                lyrics += 1
            else:
                if len(data) < 1000:
                    raise ValueError("Short audio sample")
                if item.name.startswith("Studio-"):
                    original = (Path("assets/studio") / item.name[7:]).read_bytes()
                    if data != original:
                        raise ValueError("Altered playback queue audio")
                hashes.add(hashlib.sha256(data).digest())
    if remaining or lyrics != SIDECARS or len(hashes) != TRACKS:
        raise ValueError(f"Missing {len(remaining)}, lyrics {lyrics}, distinct audio {len(hashes)}")
    print(f"{len(hashes)} distinct SHA-256 digests, {lyrics} LRC sidecars, {total} bytes")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path, help="Uncompressed .tar file to verify")
    parser.add_argument("--from-library", type=Path, help="Create a new archive from the mixed test library")
    options = parser.parse_args()
    if options.from_library:
        build(options.from_library, options.archive)
    check(options.archive)
