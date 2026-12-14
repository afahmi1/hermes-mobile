"""Small, memory-only representations of already authorized chat images."""
import hashlib
import io
import os
import threading
from functools import lru_cache

EDGE = 1200
MAX_TILE = 2 * 1024 * 1024
_decode = threading.Lock()


def _version(stat):
    return stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns


def preview(path):
    if path.suffix.lower() not in (".jpeg", ".jpg", ".png"):
        return None
    try:
        # Serialize large decodes and let a second request reuse the first one's work.
        with _decode:
            stat = path.stat()
            if not 0 < stat.st_size <= 32 * 1024 * 1024:
                return None
            return _render(path, _version(stat))
    except Exception:
        # Pillow is optional. Unsupported, damaged and changing files keep the original route.
        return None


@lru_cache(maxsize=16)
def _render(path, version):
    from PIL import Image, ImageOps

    with path.open("rb") as source:
        if _version(os.fstat(source.fileno())) != version:
            return None
        with Image.open(source, formats=("JPEG", "PNG")) as image:
            if getattr(image, "is_animated", False) or image.mode not in ("RGB", "L", "RGBA", "LA"):
                return None
            if max(image.size) <= EDGE or image.width * image.height > 64_000_000:
                return None
            if image.format == "JPEG":
                image.draft("RGB", (EDGE, EDGE))
            if image.width * image.height > 20_000_000:
                return None
            if "transparency" in image.info:
                return None
            fmt = image.format
            image.thumbnail((EDGE, EDGE), Image.Resampling.LANCZOS)
            tile = ImageOps.exif_transpose(image)
            profile = tile.info.get("icc_profile")
            tile.info.clear()
            output = io.BytesIO()
            tile.save(output, fmt, quality=88, icc_profile=profile)
        if _version(os.fstat(source.fileno())) != version:
            return None
    data = output.getvalue()
    if len(data) > MAX_TILE or len(data) >= version[2]:
        return None
    tag = '"' + hashlib.sha256(data).hexdigest() + '"'
    return data, "image/" + fmt.lower(), tag
