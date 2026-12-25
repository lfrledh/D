"""Read-only native dependency and provenance checks for engines and Apps."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat


H3_NOTICES = {
    "Licenses/h3-MIT.txt": "663e51edcd9a3a8f858018ce6924ad2895a24c269c26c39ad75325bcd0f7e5bc",
    "Licenses/h3-THIRD_PARTY_NOTICES.md": "a0d77db7d2aca0eda811ab3c386cc32b3143f2c2609a042cf4642954f0f6fb09",
}
# The Xcode verification phase can read this file and the prepared bundle,
# not the checkout's license tree. Pin each permitted record independently.
_REGISTERED = {
    "openssl@3/3.6.3": "d506254298f361be2d05d3f94f4b144b9c164dc51dfd65cc79d723d3287d1a86",
    "xz/5.8.3": "0a7bc02b000f3d5338772d57332cb365db19f92d1983c026217911ef2aa22e06",
}
_MACH_MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}
# List the actual library families. Pillow ships libavif independently.
_FORBIDDEN = (
    "ffmpeg", "ffprobe", "ffplay", "x264", "x265", "libavcodec", "libavdevice",
    "libavfilter", "libavformat", "libavutil", "libswresample", "libswscale",
    "libpostproc", "libavresample", "libvmaf",
)
_NATIVE_MARKERS = tuple(name.encode("ascii") for name in _FORBIDDEN if not name.startswith("x")) + (
    b"libx264", b"libx265", b"/x264", b"/x265", b"\0x264", b"\0x265",
    b"x264_encoder_", b"x265_encoder_", b"x264 - core", b"x265 [info]",
    b"avcodec_version", b"avformat_version",
)


def _check_binary(stream, relative, inspect_macho):
    # All slices store load commands (including weak imports, IDs and rpaths)
    # as literal strings. Inspect those and tool/symbol markers even when a
    # binary has been renamed, moved, or stripped of its executable bit.
    magic = stream.read(4)
    if magic not in _MACH_MAGICS:
        return
    if inspect_macho is not None:
        inspect_macho(relative, magic + stream.read(28))
        stream.seek(4)
    overlap = max(map(len, _NATIVE_MARKERS)) - 1
    tail = b""
    while block := stream.read(1024 * 1024):
        data = tail + block.lower()
        for marker in _NATIVE_MARKERS:
            if marker in data:
                name = marker.lstrip(b"\0").decode("ascii")
                raise ValueError(f"forbidden Mach-O dependency or tool in {relative}: {name}")
        tail = data[-overlap:]


def check_media_payload(root, *, inspect_macho=None):
    """Reject media tools anywhere in the supplied tree, without executing them."""
    def unreadable(error):
        raise error

    for directory, dirs, files in os.walk(root, onerror=unreadable, followlinks=False):
        for name in dirs + files:
            path = Path(directory) / name
            relative = path.relative_to(root)
            info = path.lstat()
            mode = info.st_mode
            link = os.readlink(path) if stat.S_ISLNK(mode) else ""
            folded = (name + "\0" + link).casefold()
            if any(item in folded for item in _FORBIDDEN):
                raise ValueError(f"forbidden media payload: {relative}")
            if name.casefold().endswith(".patch"):
                raise ValueError(f"source patch in product: {relative}")
            if stat.S_ISREG(mode):
                with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as stream:
                    opened = os.fstat(stream.fileno())
                    if not stat.S_ISREG(opened.st_mode) or not os.path.samestat(info, opened):
                        raise ValueError(f"media payload changed while opening: {relative}")
                    _check_binary(stream, relative, inspect_macho)
            elif not (stat.S_ISDIR(mode) or stat.S_ISLNK(mode)):
                raise ValueError(f"unexpected special file: {relative}")


def _index(rows, label):
    if not isinstance(rows, list) or len(rows) > 512:
        raise ValueError(label + ' list is invalid or exceeds its limit')
    result = {}
    for row in rows:
        if not isinstance(row, dict):
            raise ValueError(label + ' identity is invalid')
        name, digest = row.get('name'), row.get('sourceSHA256')
        if (not isinstance(name, str) or not name or '/' in name or '\\' in name
                or name in {'.', '..'} or not isinstance(digest, str)
                or re.fullmatch('[0-9a-f]{64}', digest) is None):
            raise ValueError(label + ' identity is invalid')
        if name in result:
            raise ValueError('duplicate ' + label + ' identity: ' + name)
        result[name] = row
    return result


def validate_native_libraries(libraries, records, *, files=None):
    """Match every relocated dependency to the approved input and its notices."""
    observed = _index(libraries, 'native library')
    if not isinstance(records, list) or len(records) > 128:
        raise ValueError('native notice registry is invalid')
    for record in records:
        digest = hashlib.sha256(json.dumps(record, sort_keys=True).encode()).hexdigest()
        if digest != _REGISTERED.get(record["component"]):
            raise ValueError("native notice registry identity differs")
    registered = _index([row for record in records for row in record['binaries']], 'registered library')
    missing = sorted(observed.keys() - registered.keys())
    if missing:
        raise ValueError('native notice is not registered: ' + ', '.join(missing))
    for name, row in observed.items():
        if row != registered[name]:
            raise ValueError('native notice source identity differs: ' + name)
    if files is not None:
        actual = {path.removeprefix('native/libs/') for path in files if path.startswith('native/libs/')}
        if actual != observed.keys():
            raise ValueError('native library inventory differs from recorded origins')
    selected = [record for record in records if any(row['name'] in observed for row in record['binaries'])]
    if files is not None and selected != records:
        raise ValueError("unreferenced native notice registration")
    for record in selected:
        for notice in record['notices']:
            path = notice['path']
            if (not isinstance(path, str) or path.startswith('/') or '..' in path.split('/')
                    or (files is not None and files.get('Licenses/native/' + path) != notice['sha256'])):
                raise ValueError('native notice file identity differs')
    return selected
