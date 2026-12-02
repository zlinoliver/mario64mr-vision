#!/usr/bin/env python3
"""
Generates an original abstract 3-layer visionOS AppIcon.solidimagestack
(Back / Middle / Front 1024x1024 RGBA PNGs + Contents.json) depicting a
glowing geometric mixed-reality portal window.

Contains zero copyrighted characters, logos, or game assets.
Uses only Python stdlib (math, struct, zlib, json) so it has no external dependencies.
"""

import json
import math
import struct
import zlib
from pathlib import Path

SIZE = 1024


def write_png(path: Path, width: int, height: int, rgba_bytes: bytearray) -> None:
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    raw = bytearray()
    stride = width * 4
    for y in range(height):
        raw.append(0)  # filter type 0 (None)
        start = y * stride
        raw.extend(rgba_bytes[start : start + stride])

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)  # 8-bit RGBA
    compressed = zlib.compress(bytes(raw), level=6)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", compressed) + chunk(b"IEND", b"")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(png)


def clamp8(v: float) -> int:
    if v <= 0.0:
        return 0
    if v >= 255.0:
        return 255
    return int(v + 0.5)


def make_back_layer() -> bytearray:
    """Opaque deep twilight radial gradient with subtle geometric horizon grid."""
    buf = bytearray(SIZE * SIZE * 4)
    cx = SIZE * 0.5
    cy = SIZE * 0.46
    for y in range(SIZE):
        ny = (y - cy) / (SIZE * 0.5)
        row_off = y * SIZE * 4
        for x in range(SIZE):
            nx = (x - cx) / (SIZE * 0.5)
            r2 = nx * nx + ny * ny
            glow = math.exp(-r2 * 1.9)
            # Deep indigo to cobalt sky gradient
            t = y / float(SIZE)
            r = 16.0 + 28.0 * glow + 10.0 * (1.0 - t)
            g = 24.0 + 78.0 * glow + 26.0 * (1.0 - t)
            b = 62.0 + 135.0 * glow + 58.0 * (1.0 - t)

            # Subtle horizon glow band
            band = math.exp(-((t - 0.66) * 9.0) ** 2)
            r += 34.0 * band
            g += 72.0 * band
            b += 92.0 * band

            idx = row_off + x * 4
            buf[idx] = clamp8(r)
            buf[idx + 1] = clamp8(g)
            buf[idx + 2] = clamp8(b)
            buf[idx + 3] = 255
    return buf


def sdf_round_rect(x: float, y: float, hw: float, hh: float, rad: float) -> float:
    qx = abs(x) - (hw - rad)
    qy = abs(y) - (hh - rad)
    return math.hypot(max(qx, 0.0), max(qy, 0.0)) + min(max(qx, qy), 0.0) - rad


def make_middle_layer() -> bytearray:
    """Transparent layer with a glowing 16:9 mixed-reality portal window frame."""
    buf = bytearray(SIZE * SIZE * 4)
    cx = SIZE * 0.5
    cy = SIZE * 0.5
    hw = SIZE * 0.34
    hh = SIZE * 0.24
    rad = SIZE * 0.045
    thickness = SIZE * 0.022

    for y in range(SIZE):
        py = y - cy
        row_off = y * SIZE * 4
        for x in range(SIZE):
            px = x - cx
            d = sdf_round_rect(px, py, hw, hh, rad)
            ring = abs(d) - thickness * 0.5

            # Soft interior portal wash
            inner_alpha = 0.0
            if d < 0.0:
                inner_alpha = 0.22 * math.exp(-((px / hw) ** 2 + (py / hh) ** 2) * 0.7)

            # Crisp metallic/cyan-gold frame + soft outer bloom
            frame_alpha = 0.0
            if ring <= 0.0:
                frame_alpha = 1.0
            elif ring < 3.0:
                frame_alpha = 1.0 - ring / 3.0

            bloom = 0.55 * math.exp(-max(ring, 0.0) * 0.045)
            alpha = min(1.0, max(frame_alpha, bloom, inner_alpha))
            if alpha <= 0.002:
                continue

            # Diagonal sheen along the portal frame
            sheen = 0.5 + 0.5 * math.sin((px - py) * 0.0065)
            r = (95.0 + 145.0 * sheen) * frame_alpha + 70.0 * (1.0 - frame_alpha)
            g = (205.0 + 45.0 * sheen) * frame_alpha + 185.0 * (1.0 - frame_alpha)
            b = (255.0 - 40.0 * sheen) * frame_alpha + 255.0 * (1.0 - frame_alpha)

            idx = row_off + x * 4
            buf[idx] = clamp8(r)
            buf[idx + 1] = clamp8(g)
            buf[idx + 2] = clamp8(b)
            buf[idx + 3] = clamp8(alpha * 255.0)
    return buf


def make_front_layer() -> bytearray:
    """Transparent foreground layer: floating abstract diamond/prism emblem emerging from the portal."""
    buf = bytearray(SIZE * SIZE * 4)
    cx = SIZE * 0.5
    cy = SIZE * 0.49
    scale = SIZE * 0.16

    for y in range(SIZE):
        py = (y - cy) / scale
        row_off = y * SIZE * 4
        for x in range(SIZE):
            px = (x - cx) / scale
            # Rotated rounded diamond (octahedron silhouette)
            d = (abs(px) * 0.92 + abs(py) * 0.78) - 1.0
            edge = 0.0
            if d <= 0.0:
                edge = 1.0
            elif d < 0.03:
                edge = 1.0 - d / 0.03

            halo = 0.42 * math.exp(-max(d, 0.0) * 3.8)
            alpha = min(1.0, max(edge, halo))
            if alpha <= 0.002:
                continue

            if edge > 0.05:
                # Faceted warm gold/amber prism shading
                facet = 0.85 + 0.15 * (1.0 if px < 0 else -1.0) - 0.18 * py
                r = 255.0 * facet
                g = 212.0 * facet
                b = 92.0 * facet
            else:
                r, g, b = 255.0, 215.0, 120.0

            idx = row_off + x * 4
            buf[idx] = clamp8(r)
            buf[idx + 1] = clamp8(g)
            buf[idx + 2] = clamp8(b)
            buf[idx + 3] = clamp8(alpha * 255.0)
    return buf


def write_json(path: Path, obj: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2) + "\n", encoding="utf-8")


def main() -> None:
    repo = Path(__file__).resolve().parent.parent
    assets = repo / "VisionHost" / "Assets.xcassets"
    stack = assets / "AppIcon.solidimagestack"

    write_json(assets / "Contents.json", {"info": {"author": "xcode", "version": 1}})
    write_json(
        stack / "Contents.json",
        {
            "info": {"author": "xcode", "version": 1},
            "layers": [
                {"filename": "Front.imagestacklayer"},
                {"filename": "Middle.imagestacklayer"},
                {"filename": "Back.imagestacklayer"},
            ],
        },
    )

    layers = [
        ("Back", make_back_layer),
        ("Middle", make_middle_layer),
        ("Front", make_front_layer),
    ]
    for name, builder in layers:
        layer_dir = stack / f"{name}.imagestacklayer"
        write_json(layer_dir / "Contents.json", {"info": {"author": "xcode", "version": 1}})
        imageset = layer_dir / "Content.imageset"
        png_name = f"{name}.png"
        write_json(
            imageset / "Contents.json",
            {
                "images": [{"filename": png_name, "idiom": "vision", "scale": "2x"}],
                "info": {"author": "xcode", "version": 1},
            },
        )
        print(f"Generating {name} layer ({SIZE}x{SIZE})...", flush=True)
        write_png(imageset / png_name, SIZE, SIZE, builder())

    print(f"Generated 3-layer visionOS icon at {stack}", flush=True)


if __name__ == "__main__":
    main()
