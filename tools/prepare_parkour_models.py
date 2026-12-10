"""Turns the raw Sketchfab downloads listed in assets/parkour/CREDITS.md into the parkour pieces in assets/parkour
(metres, bottom centre, one clean mesh, light enough). Download them as glTF binary and name them
mario_brick_block.glb, rope_bridge.glb, warp_pipe.glb, coin.glb, flagpole.glb, castle_small.glb.

Blender -b --factory-startup -P tools/prepare_parkour_models.py -- <folder with the downloads> assets/parkour
"""
import json, math, pathlib, random, struct, sys, tempfile
import bpy, bmesh
import numpy as np
from mathutils import Matrix, Vector

RAW, OUT = map(pathlib.Path, sys.argv[sys.argv.index("--") + 1:][:2])
OUT.mkdir(parents=True, exist_ok=True)
TMP = pathlib.Path(tempfile.mkdtemp())
random.seed(7)


def read_glb(path):
    d = path.read_bytes()
    n = struct.unpack("<I", d[12:16])[0]
    return json.loads(d[20:20 + n]), d[28 + n:]


def load(name):
    """Imports a file without animation; old specular-glossiness materials become plain base colour."""
    g, blob = read_glb(RAW / name)
    images = []
    for im in g.get("images", []):
        v = g["bufferViews"][im["bufferView"]]
        o = v.get("byteOffset", 0)
        images.append((im["mimeType"], blob[o:o + v["byteLength"]]))
    mats = {}
    for m in g["materials"]:
        sg = m.get("extensions", {}).pop("KHR_materials_pbrSpecularGlossiness", None)
        p = m.get("pbrMetallicRoughness", {})
        f, t = (sg.get("diffuseFactor"), sg.get("diffuseTexture")) if sg else (p.get("baseColorFactor"), p.get("baseColorTexture"))
        mats[m["name"]] = (tuple((f or [1, 1, 1, 1])[:3]), images[g["textures"][t["index"]]["source"]] if t else None)
        m.pop("extensions", None)
    g.pop("animations", None)
    g.pop("extensionsUsed", None); g.pop("extensionsRequired", None)
    j = json.dumps(g).encode(); j += b" " * (-len(j) % 4)
    f = TMP / name
    f.write_bytes(struct.pack("<III", 0x46546C67, 2, 28 + len(j) + len(blob)) + struct.pack("<II", len(j), 0x4E4F534A) + j
                  + struct.pack("<II", len(blob), 0x004E4942) + blob)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.import_scene.gltf(filepath=str(f))
    bpy.context.view_layer.update()
    objs = []
    for o in [o for o in bpy.context.scene.objects if o.type == "MESH" and o.data.materials and o.data.materials[0]]:
        o.data = o.data.copy()
        o.data.transform(o.matrix_world)
        if o.matrix_world.determinant() < 0: o.data.flip_normals()
        o.parent = None
        o.matrix_world = Matrix()
        objs.append(o)
    return objs, mats, g["asset"].get("extras", {})


def edit(o, f):
    b = bmesh.new(); b.from_mesh(o.data); f(b); b.to_mesh(o.data); b.free(); o.data.update()


def decimate(o, ratio):
    m = o.modifiers.new("d", "DECIMATE"); m.ratio = ratio
    o.data = bpy.data.meshes.new_from_object(o.evaluated_get(bpy.context.evaluated_depsgraph_get()))
    o.modifiers.clear()


def simplify(o, angle=0.03):
    """Merges split vertices and flat areas: the same shape with far fewer triangles."""
    def f(b):
        size = max((max(v.co[i] for v in b.verts) - min(v.co[i] for v in b.verts)) for i in range(3))
        bmesh.ops.remove_doubles(b, verts=b.verts, dist=size * 1e-5)
        bmesh.ops.dissolve_limit(b, angle_limit=angle, verts=b.verts, edges=b.edges, delimit={"MATERIAL"})
    edit(o, f)
    for p in o.data.polygons: p.use_smooth = False


def islands(o):
    """Connected piece number per vertex."""
    parent = list(range(len(o.data.vertices)))
    def find(a):
        while parent[a] != a: parent[a] = parent[parent[a]]; a = parent[a]
        return a
    for e in o.data.edges: parent[find(e.vertices[0])] = find(e.vertices[1])
    return [find(i) for i in range(len(parent))]


def triangles(o, color, scale=1.0, uvscale=True):
    """[(pos, normal, uv, colour)] per corner; color is a constant or f(vertex index, position, normal)."""
    me = o.data
    me.calc_loop_triangles()
    uv = me.uv_layers.active
    out = []
    for t in me.loop_triangles:
        for l, v in zip(t.loops, t.vertices):
            p, n = me.vertices[v].co, me.corner_normals[l].vector
            u = uv.data[l].uv if uv else (0, 0)
            c = color(v, p, n) if callable(color) else color
            out.append((tuple(p), tuple(n), (u[0], 1 - u[1]), c))
    return out


def save(name, parts, size, extras, offset=(0, 0, 0), scale=(1, 1, 1), note=""):
    """parts: [(corners, image or None)], Blender axes -> glTF (Y up, front +Z). size: collision w, h, d in metres."""
    blob, views, acc, prims, mats, imgs, texs = b"", [], [], [], [], [], []
    def view(d):
        nonlocal blob
        blob += b"\0" * (-len(blob) % 4)
        views.append({"buffer": 0, "byteOffset": len(blob), "byteLength": len(d)}); blob += d
        return len(views) - 1
    def add(a, typ, comp=5126):
        acc.append({"bufferView": view(a.tobytes()), "componentType": comp, "count": len(a), "type": typ})
        if typ == "VEC3": acc[-1]["min"], acc[-1]["max"] = [float(x) for x in a.min(0)], [float(x) for x in a.max(0)]
        return len(acc) - 1
    total, lo, hi = 0, [], []
    for corners, image in parts:
        if not corners: continue
        p = (np.array([c[0] for c in corners]) + offset) * scale
        n = np.array([c[1] for c in corners]) / scale
        n /= np.maximum(np.linalg.norm(n, axis=1, keepdims=True), 1e-9)
        swap = lambda a: np.stack([a[:, 0], a[:, 2], -a[:, 1]], 1).astype("<f4")
        rows = np.hstack([swap(p), swap(n), np.array([c[2] for c in corners], "<f4"), np.array([c[3] for c in corners], "<f4")]).astype("<f4")
        rows, idx = np.unique(rows.round(6), axis=0, return_inverse=True)
        idx = idx.reshape(-1)
        mat = {"pbrMetallicRoughness": {"metallicFactor": 0, "roughnessFactor": 0.8}, "doubleSided": True}
        if image:
            imgs.append({"bufferView": view(image[1]), "mimeType": image[0]}); texs.append({"source": len(imgs) - 1})
            mat["pbrMetallicRoughness"]["baseColorTexture"] = {"index": len(texs) - 1}
        mats.append(mat)
        prims.append({"attributes": {"POSITION": add(rows[:, 0:3], "VEC3"), "NORMAL": add(rows[:, 3:6], "VEC3"), "TEXCOORD_0": add(rows[:, 6:8], "VEC2"),
                                     "COLOR_0": add(rows[:, 8:11], "VEC3")}, "indices": add(idx.astype("<u4").reshape(-1, 1), "SCALAR", 5125), "material": len(mats) - 1})
        total += len(corners) // 3; lo.append(rows[:, :3].min(0)); hi.append(rows[:, :3].max(0))
    blob += b"\0" * (-len(blob) % 4)
    info = {k: extras[k] for k in ("title", "author", "license", "source") if k in extras}
    info["changes"], info["parkourCollision"] = note, [round(float(x), 4) for x in size]
    g = {"asset": {"version": "2.0", "extras": info}, "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0}], "meshes": [{"primitives": prims}],
         "materials": mats, "accessors": acc, "bufferViews": views, "buffers": [{"byteLength": len(blob)}]}
    if imgs: g["images"], g["textures"] = imgs, texs
    j = json.dumps(g).encode(); j += b" " * (-len(j) % 4)
    (OUT / name).write_bytes(struct.pack("<III", 0x46546C67, 2, 28 + len(j) + len(blob)) + struct.pack("<II", len(j), 0x4E4F534A) + j
                             + struct.pack("<II", len(blob), 0x004E4942) + blob)
    print("MODEL", name, total, "triangles", "box cm", (np.min(lo, 0) * 100).round(1), (np.max(hi, 0) * 100).round(1), len(prims), "parts")


def bounds(objs):
    a = np.array([v.co[:] for o in objs for v in o.data.vertices])
    return a.min(0), a.max(0)


def mix(a, b, t): return tuple(x + (y - x) * max(0.0, min(1.0, t)) for x, y in zip(a, b))


def mul(a, k): return tuple(x * k for x in a)


def to_linear(c): return tuple((x / 12.92 if x <= 0.04045 else ((x + 0.055) / 1.055) ** 2.4) for x in c)


def flat_colour(image):
    """Colour of a one-colour picture (linear)."""
    f = TMP / "flat.png"; f.write_bytes(image[1])
    im = bpy.data.images.load(str(f), check_existing=False)
    px = np.array(im.pixels[:]).reshape(-1, 4)
    assert px[:, :3].std(0).max() < 0.02
    return to_linear(px[:, :3].mean(0))


# Brick block: two one-colour pictures become colours, each brick slightly different.
objs, mats, ex = load("mario_brick_block.glb")
corners = []
lo, hi = bounds(objs)
for o in objs:
    f, im = mats[o.data.materials[0].name.split(".")[0]] if o.data.materials[0].name in mats else mats[o.data.materials[0].name]
    c = flat_colour(im)
    simplify(o, 0.01)
    ids = islands(o); shade = {i: random.uniform(0.86, 1.14) for i in set(ids)}
    outside = "Outside" in o.data.materials[0].name
    corners += triangles(o, (lambda v, p, n, c=c, ids=ids, shade=shade: mul(c, shade[ids[v]])) if outside else c)
k = 0.10 / (hi - lo)
save("block.glb", [(corners, None)], (0.10, 0.10, 0.10), ex, (-(lo[0] + hi[0]) / 2, -(lo[1] + hi[1]) / 2, -lo[2]), k, "resized, flat regions merged, colours varied per brick")

# Bridge: without the two earth banks, sag taken out so it matches flat collision, far fewer triangles.
objs, mats, ex = load("rope_bridge.glb")
drop = ("pCube22", "pCube23", "pPlane6", "pPlane7", "pPlane8", "pPlane9", "pCylinder12", "pCylinder13", "pCylinder14", "pCylinder15",
        "pCylinder16", "pCylinder17", "pCylinder18", "pCylinder19", "pCube14")
objs = [o for o in objs if o.name.split("_")[0] not in drop]
def centre_y(o): a, b = bounds([o]); return (a[1] + b[1]) / 2
objs = [o for o in objs if -17.5 < centre_y(o) < 11.5]      # rope rings of the removed outer posts
deck = [o for o in objs if o.data.materials[0].name == "aiStandardSurface11"]
mid = np.array([[(a[1] + b[1]) / 2, (a[2] + b[2]) / 2] for a, b in (bounds([o]) for o in deck)])
sag = np.poly1d(np.polyfit(mid[:, 0], mid[:, 1], 2))
y0, y1 = bounds(deck)[0][1], bounds(deck)[1][1]
for o in objs:
    simple = o.name.startswith("pTorus")
    tri = sum(len(p.vertices) - 2 for p in o.data.polygons)
    decimate(o, 0.06 if simple else min(1, 110 / tri) if o in deck else min(1, 260 / tri))
    for v in o.data.vertices: v.co.z -= sag(min(max(v.co.y, y0), y1))
    o.data.update()
lo, hi = bounds(deck)
tops = [bounds([o])[1][2] for o in deck]
s = (0.13 / (hi[0] - lo[0]), 0.44 / (hi[1] - lo[1]), 0.012)
groups = {}
for o in objs:
    f, im = mats[o.data.materials[0].name]
    groups.setdefault(o.data.materials[0].name, ([], im))[0].extend(triangles(o, f))
save("bridge.glb", list(groups.values()), (0.13, max(0.01, (float(np.median(tops)) - lo[2]) * s[2]), 0.44), ex,
     (-(lo[0] + hi[0]) / 2, -(lo[1] + hi[1]) / 2, -lo[2]), s, "banks removed, straightened, simplified, resized")

# Pipe: no texture. Painted light and dark stripes round it, dark inside; a little shorter.
objs, mats, ex = load("warp_pipe.glb")
lo, hi = bounds(objs)
cx, cy, R, cut = (lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2, (hi[0] - lo[0]) / 2, 0.69
for o in objs:
    for v in o.data.vertices:
        if v.co.z < lo[2] + 0.3: v.co.z += cut
    o.data.update()
lo, hi = bounds(objs)
G = (0.010, 0.40, 0.035)
def pipe(v, p, n):
    x, y = p[0] - cx, p[1] - cy
    inward = n[0] * x + n[1] * y < -0.2 * math.hypot(x, y)
    if inward or (n[2] > 0.5 and p[2] < hi[2] - 0.1): return mul(G, 0.08 + 0.5 * max(0, (p[2] - hi[2] + 0.7) / 0.7))
    if n[2] > 0.5: return mul(G, 1.5)
    a = math.atan2(x, -y)       # 0 = front
    shine = math.exp(-((a + 0.75) / 0.22) ** 2) + 0.35 * math.exp(-((a + 0.25) / 0.10) ** 2)
    return mix(mul(G, 0.75 + 0.35 * math.cos(a + 0.7)), (0.50, 1.0, 0.42), 0.75 * shine)
s = 0.13 / (2 * R)
save("pipe.glb", [(sum((triangles(o, pipe) for o in objs), []), None)], (0.13, (hi[2] - lo[2]) * s, 0.13), ex, (-cx, -cy, -lo[2]), (s,) * 3,
     "shortened, painted shading, resized")

# Coin: no texture. Turned to the front, bright rim and darker recess.
objs, mats, ex = load("coin.glb")
for o in objs: o.data.transform(Matrix.Rotation(math.pi / 2, 4, "Z"))
lo, hi = bounds(objs)
c, R, T = (lo + hi) / 2, (hi[2] - lo[2]) / 2, (hi[1] - lo[1]) / 2
def coin(v, p, n):
    rr, depth = math.hypot(p[0] - c[0], p[2] - c[2]) / R, abs(p[1] - c[1]) / T
    if rr > 0.97 and abs(n[1]) < 0.7: return (0.80, 0.42, 0.03)
    return mix((0.62, 0.22, 0.008), (1.0, 0.68, 0.07), (depth - 0.55) / 0.4)
s = 0.10 / (2 * R)
save("coin.glb", [(sum((triangles(o, coin) for o in objs), []), None)], (0.10, 0.10, 2 * T * s), ex, (-c[0], -c[1], -lo[2]), (s,) * 3,
     "animation removed, turned, coloured, resized")

# Flagpole (start): pole shortened so that flag and base stay visible at this size, and a disc that marks the start.
objs, mats, ex = load("flagpole.glb")
lo, hi = bounds(objs)
cut = (hi[2] - lo[2]) * 0.50
for o in objs:
    for v in o.data.vertices:
        if v.co.z > lo[2] + (hi[2] - lo[2]) * 0.5: v.co.z -= cut
    o.data.update()
base = min(objs, key=lambda o: bounds([o])[1][2])
blo, bhi = bounds([base])
lo, hi = bounds(objs)
s = 0.28 / (hi[2] - lo[2])
parts = {}
for o in objs:
    f, im = mats[o.data.materials[0].name]
    parts.setdefault(o.data.materials[0].name, ([], im))[0].extend(triangles(o, f))
off = np.array([-(blo[0] + bhi[0]) / 2, -(blo[1] + bhi[1]) / 2, -lo[2]])
disc, N = [], 32
for i in range(N):
    a, b = (2 * math.pi * k / N for k in (i, i + 1))
    for r0, r1, c in ((0, 0.072, (0.07, 0.45, 0.06)), (0.072, 0.09, (0.85, 0.85, 0.85))):
        q = [(r0 * math.cos(a), r0 * math.sin(a)), (r1 * math.cos(a), r1 * math.sin(a)), (r1 * math.cos(b), r1 * math.sin(b)), (r0 * math.cos(b), r0 * math.sin(b))]
        for t in ((0, 1, 2), (0, 2, 3)) if r0 else ((0, 1, 2),):
            disc += [(tuple(np.array([q[j][0], q[j][1], 0.003]) / s - off), (0, 0, 1), (0, 0), c) for j in t]
save("start.glb", list(parts.values()) + [(disc, None)], (0.18, 0.28, 0.18), ex, off, (s,) * 3, "pole shortened, start disc added, resized")

# Castle (finish): no texture, but its bricks are real geometry. Merged flat areas, each brick slightly different.
objs, mats, ex = load("castle_small.glb")
lo, hi = bounds(objs)
corners = []
for o in objs:
    f, im = mats[o.data.materials[0].name]
    before = sum(len(p.vertices) - 2 for p in o.data.polygons)
    simplify(o, 0.05)
    if before > 1000: decimate(o, 9000 / sum(len(p.vertices) - 2 for p in o.data.polygons))
    after = sum(len(p.vertices) - 2 for p in o.data.polygons)
    print("CASTLE", o.name, before, "->", after)
    ids = islands(o); shade = {i: random.uniform(0.82, 1.2) for i in set(ids)}
    bricks = before > 1000
    base_c = (0.40, 0.135, 0.018) if bricks else f
    corners += triangles(o, (lambda v, p, n, ids=ids, shade=shade, c=base_c: mul(c, shade[ids[v]])) if bricks else base_c)
s = 0.26 / (hi[0] - lo[0])
save("finish.glb", [(corners, None)], (hi - lo)[[0, 2, 1]] * s, ex, (-(lo[0] + hi[0]) / 2, -(lo[1] + hi[1]) / 2, -lo[2]), (s,) * 3,
     "flat regions merged, colours varied per brick, resized")
