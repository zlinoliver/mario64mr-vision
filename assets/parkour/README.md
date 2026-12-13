# Parkour models

The `.glb` files here replace the built-in parkour pieces; they are copied into the app when it is built. Any that
are missing keep the built-in shape. The models in this folder are free Sketchfab models under CC BY 4.0: see
[CREDITS.md](CREDITS.md). To use your own, replace a file and build again.

| File | Replaces | Width x height x depth |
|---|---|---|
| `block.glb` | block | 10 x 10 x 10 cm |
| `ramp.glb` | ramp, high end toward -Z (none here: the built-in one is used) | 14 x 10 x 24 cm |
| `bridge.glb` | bridge, long side along Z | 13 x 1 x 44 cm |
| `pipe.glb` | pipe (two of them carry Mario from one to the other) | 13 x 10 x 13 cm |
| `bounce.glb` | bounce pad | 14 x 2 x 14 cm |
| `coin.glb` | coin (the built-in shape is a crystal; it spins and floats by itself) | about 6 x 10 x 2 cm |
| `start.glb` | start | 18 x 20 x 18 cm |
| `finish.glb` | finish | about 25 x 25 x 25 cm |

- glTF 2.0 binary, Y up, front toward +Z, textures (PNG or JPEG) embedded, no Draco or meshopt compression.
- Base colour texture, base colour and vertex colours are used; normal maps, metalness, transparency and
  animation are ignored.
- At most 20,000 triangles each; aim for 2,000 (10,000 for the finish). Textures over 1024 px are scaled down.
- The model is centred and put on the ground. One more than twice or less than half the expected size is scaled to fit.
- Collision is a simple shape of the model's size: a box (block, bridge), a wedge (ramp) or a cylinder (pipe, bounce pad).
  Coins, start and finish are not solid.
- A model whose solid part differs from its look (a bridge with railings) can say so in the file:
  `asset.extras.parkourCollision = [width, height, depth]` in metres. It is then used as it is, without centring or scaling.

The ready-made levels are laid out for exactly these sizes of block, ramp, bridge and pipe.

Check the files without the headset (writes `build/captures/16_models.png`):

    build/DerivedData/Build/Products/Debug/Mario64MRMac.app/Contents/MacOS/Mario64MRMac --check-parkour-models assets/parkour
