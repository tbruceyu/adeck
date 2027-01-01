#!/usr/bin/env python3
"""Detect blank or flat-color (e.g. black-screen) renders in a macOS window screenshot.

Samples the interior of the image (skipping the top macOS titlebar/traffic-light strip
and outer window border) and exits:
  0 -> healthy non-blank content
  2 -> blank / flat-color render detected
  1 -> invalid arguments or unreadable image
"""

from __future__ import annotations

import json
import math
import os
import struct
import subprocess
import sys
import tempfile


def load_rgb_pixels(path: str) -> tuple[int, int, bytes]:
    try:
        from PIL import Image  # type: ignore

        with Image.open(path) as img:
            rgb = img.convert("RGB")
            return rgb.width, rgb.height, rgb.tobytes()
    except ImportError:
        pass

    # Zero-dependency macOS fallback via sips -> 24-bit uncompressed BMP.
    with tempfile.NamedTemporaryFile(suffix=".bmp", delete=False) as tmp:
        bmp_path = tmp.name
    try:
        subprocess.run(
            ["/usr/bin/sips", "-s", "format", "bmp", path, "--out", bmp_path],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        with open(bmp_path, "rb") as f:
            data = f.read()
        if data[:2] != b"BM":
            raise ValueError("Unexpected BMP header")
        pixel_offset = struct.unpack_from("<I", data, 10)[0]
        width, raw_height = struct.unpack_from("<ii", data, 18)
        bpp = struct.unpack_from("<H", data, 28)[0]
        if bpp not in (24, 32):
            raise ValueError(f"Unsupported BMP bit depth: {bpp}")
        top_down = raw_height < 0
        height = abs(raw_height)
        bytes_per_px = bpp // 8
        row_stride = ((width * bytes_per_px + 3) // 4) * 4
        out = bytearray(width * height * 3)
        for y in range(height):
            src_y = y if top_down else (height - 1 - y)
            row_start = pixel_offset + src_y * row_stride
            dst_row = y * width * 3
            for x in range(width):
                p = row_start + x * bytes_per_px
                d = dst_row + x * 3
                # BMP stores BGR(A)
                out[d] = data[p + 2]
                out[d + 1] = data[p + 1]
                out[d + 2] = data[p]
        return width, height, bytes(out)
    finally:
        try:
            os.unlink(bmp_path)
        except OSError:
            pass


def analyze(path: str) -> dict:
    width, height, rgb = load_rgb_pixels(path)
    if width < 40 or height < 80:
        raise ValueError(f"Image too small to analyze: {width}x{height}")

    top_inset = min(max(int(height * 0.12), 40), height // 3)
    edge_x = max(int(width * 0.03), 8)
    bottom_inset = max(int(height * 0.03), 8)

    min_x, max_x = edge_x, max(edge_x + 1, width - edge_x)
    min_y, max_y = top_inset, max(top_inset + 1, height - bottom_inset)
    step_x = max((max_x - min_x) // 96, 1)
    step_y = max((max_y - min_y) // 96, 1)

    sample_count = 0
    lum_sum = 0.0
    lum_sq_sum = 0.0
    buckets: dict[int, int] = {}

    for y in range(min_y, max_y, step_y):
        row_offset = y * width * 3
        for x in range(min_x, max_x, step_x):
            off = row_offset + x * 3
            r, g, b = rgb[off], rgb[off + 1], rgb[off + 2]
            lum = (0.299 * r + 0.587 * g + 0.114 * b) / 255.0
            lum_sum += lum
            lum_sq_sum += lum * lum
            bucket = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
            buckets[bucket] = buckets.get(bucket, 0) + 1
            sample_count += 1

    mean = lum_sum / sample_count
    variance = max(lum_sq_sum / sample_count - mean * mean, 0.0)
    stddev = math.sqrt(variance)
    dominant = max(buckets.values())
    non_dominant_ratio = (sample_count - dominant) / sample_count
    distinct_colors = len(buckets)

    looks_blank = stddev < 0.008 and non_dominant_ratio < 0.015 and distinct_colors <= 3
    return {
        "path": path,
        "width": width,
        "height": height,
        "luminance_stddev": round(stddev, 6),
        "non_dominant_ratio": round(non_dominant_ratio, 6),
        "distinct_colors": distinct_colors,
        "looks_blank": looks_blank,
    }


def main() -> int:
    if len(sys.argv) != 2:
        print("Usage: check_blank_screenshot.py <image-path>", file=sys.stderr)
        return 1
    path = sys.argv[1]
    if not os.path.isfile(path):
        print(f"File not found: {path}", file=sys.stderr)
        return 1
    try:
        result = analyze(path)
    except Exception as exc:  # noqa: BLE001
        print(f"Failed to analyze {path}: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(result, ensure_ascii=False))
    return 2 if result["looks_blank"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
