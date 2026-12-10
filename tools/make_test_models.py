#!/usr/bin/env python3
"""Writes small .glb files that exercise the parkour model reader: make_test_models.py <folder>"""
import json, math, pathlib, struct, sys, zlib


def png(w, h, f):
    raw = b"".join(b"\0" + b"".join(bytes(f(x, y)) for x in range(w)) for y in range(h))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")


def glb(path, pos, uv=None, idx=None, node=None, image=None, factor=(1, 1, 1, 1), required=None):
    blob, views, acc = b"", [], []
    def view(d):
        nonlocal blob
        blob += b"\0" * (-len(blob) % 4)
        views.append({"buffer": 0, "byteOffset": len(blob), "byteLength": len(d)})
        blob += d
        return len(views) - 1
    def add(rows, typ, fmt, comp):
        acc.append({"bufferView": view(b"".join(struct.pack("<" + fmt, *r) for r in rows)), "componentType": comp, "count": len(rows), "type": typ})
        if typ == "VEC3":
            acc[-1]["min"], acc[-1]["max"] = [min(c) for c in zip(*rows)], [max(c) for c in zip(*rows)]
        return len(acc) - 1
    prim = {"attributes": {"POSITION": add(pos, "VEC3", "3f", 5126)}, "material": 0}
    if uv: prim["attributes"]["TEXCOORD_0"] = add(uv, "VEC2", "2f", 5126)
    if idx: prim["indices"] = add([(i,) for i in idx], "SCALAR", "H", 5123)
    pbr = {"baseColorFactor": list(factor)}
    g = {"asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [dict({"mesh": 0}, **(node or {}))],
         "meshes": [{"primitives": [prim]}], "materials": [{"pbrMetallicRoughness": pbr}], "accessors": acc, "bufferViews": views}
    if image:
        g["images"], g["textures"] = [{"bufferView": view(image), "mimeType": "image/png"}], [{"source": 0}]
        pbr["baseColorTexture"] = {"index": 0}
    if required: g["extensionsRequired"] = g["extensionsUsed"] = required
    blob += b"\0" * (-len(blob) % 4)
    g["buffers"] = [{"byteLength": len(blob)}]
    j = json.dumps(g).encode()
    j += b" " * (-len(j) % 4)
    path.write_bytes(struct.pack("<III", 0x46546C67, 2, 28 + len(j) + len(blob)) + struct.pack("<II", len(j), 0x4E4F534A) + j + struct.pack("<II", len(blob), 0x004E4942) + blob)


def box(x, y, z):
    pos, uv, idx = [], [], []
    for a, u, v in [((1, 0, 0), (0, 0, -1), (0, 1, 0)), ((-1, 0, 0), (0, 0, 1), (0, 1, 0)), ((0, 1, 0), (1, 0, 0), (0, 0, -1)),
                    ((0, -1, 0), (1, 0, 0), (0, 0, 1)), ((0, 0, 1), (1, 0, 0), (0, 1, 0)), ((0, 0, -1), (-1, 0, 0), (0, 1, 0))]:
        n = len(pos)
        for s, t in [(-1, -1), (1, -1), (1, 1), (-1, 1)]:
            pos.append(tuple((a[i] + s * u[i] + t * v[i]) * (x, y, z)[i] / 2 for i in range(3)))
            uv.append(((s + 1) / 2, (1 - t) / 2))
        idx += [n, n + 1, n + 2, n, n + 2, n + 3]
    return pos, uv, idx


def cylinder(r, h, n=24):
    p = []
    for i in range(n):
        (c, s), (d, t) = [(r * math.cos(2 * math.pi * k / n), r * math.sin(2 * math.pi * k / n)) for k in (i, i + 1)]
        a, b, e, f = (c, 0, s), (d, 0, t), (d, h, t), (c, h, s)
        p += [a, e, b, a, f, e, (0, h, 0), e, f, (0, 0, 0), a, b]
    return p


out = pathlib.Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)
# Grey stones with a red corner at the top left of each face: shows a flipped texture. Modelled in centimetres.
stone = png(64, 64, lambda x, y: (220, 40, 40) if x < 16 and y < 16 else (90, 90, 95) if y % 16 == 0 or (x + 16 * (y // 16 % 2)) % 32 == 0 else (170, 165, 155))
p, u, i = box(10, 10, 10)
glb(out / "block.glb", p, u, i, image=stone)
glb(out / "pipe.glb", cylinder(0.07, 0.10), factor=(0.1, 0.25, 0.6, 1))
# A disc lying down, stood up by its node's rotation, with its origin far away.
q = math.sqrt(0.5)
glb(out / "coin.glb", cylinder(0.05, 0.015), node={"rotation": [q, 0, 0, q], "translation": [3, 1, -2]}, factor=(0.9, 0.6, 0.1, 1))
p, u, i = box(0.25, 0.25, 0.2)
glb(out / "finish.glb", p, u, i, image=stone)
glb(out / "ramp.glb", p, u, i, required=["KHR_draco_mesh_compression"])     # must be refused
(out / "start.glb").write_bytes(b"not a model")                              # must be refused
