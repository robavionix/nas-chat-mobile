"""StripEncoder must match encode_strip: same strip order, mime and (decoded) picture, for every profile.

Run inside the built image: /opt/nas-chat-mobile/venv/bin/python tests/check_parallel_encode.py mobile/server.py
"""
import ast
import io
import os
import sys

import numpy as np
from PIL import Image, ImageDraw

source = open(sys.argv[1], encoding='utf-8').read()
tree = ast.parse(source)
wanted = {'jpeg', 'motion_jpeg', 'encode_strip', 'strip_profile', 'StripEncoder'}
nodes = [n for n in tree.body if getattr(n, 'name', None) in wanted]
# The optional-import block of the patch.
nodes += [n for n in tree.body if isinstance(n, ast.Try) and '_simplejpeg' in ast.unparse(n)]
nodes += [n for n in tree.body if isinstance(n, ast.Assign) and ast.unparse(n.targets[0]) in ('_SUBSAMPLING', '_PENDING')]
assert {getattr(n, 'name', None) for n in nodes} >= wanted, 'helpers missing'
namespace = {'io': io, 'os': os, 'Image': Image}
exec(compile(ast.Module(body=sorted(nodes, key=lambda n: n.lineno), type_ignores=[]), 'server-helpers', 'exec'), namespace)
assert namespace['_simplejpeg'] is not None, 'simplejpeg/numpy missing in this image'
StripEncoder, encode_strip = namespace['StripEncoder'], namespace['encode_strip']

width, height, stride = 1290, 1100, 1296 * 4
picture = Image.new('RGB', (width, height), (245, 246, 247))
draw = ImageDraw.Draw(picture)
for y in range(20, height - 60, 90):
    draw.rounded_rectangle((60 + y % 300, y, 900 + y % 200, y + 70), 14, fill=(149, 236, 105) if y % 180 else (255, 255, 255))
    for x in range(90 + y % 300, 860, 30):
        draw.rectangle((x, y + 20, x + 18, y + 48), fill=(25 + x % 60, 25, 30 + y % 90))
pixels = np.zeros((height, stride // 4, 4), np.uint8)
pixels[:, :width, :3] = np.asarray(picture)[:, :, ::-1]
data = pixels.tobytes()
image = Image.frombuffer('RGB', (width, height), data, 'raw', 'BGRX', stride, 1)


def decoded(blob):
    return np.asarray(Image.open(io.BytesIO(blob)).convert('RGB'), int)


cases = [((), {}), ((False, False, 'clear', False), {}), ((True, False, 'clear'), {}), ((True, True, 'lossless'), {}),
         ((False, False, 'lossless', False), {}), ((False, False, 'lossless', True), {}), ((True, False, 'adaptive'), {}),
         ((False, True, 'adaptive'), {}), ((), {'quality': 'lossless'}), ((), {'quality': 'adaptive'})]
for depth in (4, 3):
    if depth == 3:
        reduced = image.reduce(2)
        frame_data, frame_stride, frame_image = reduced.tobytes(), reduced.width * 3, reduced
    else:
        frame_data, frame_stride, frame_image = data, stride, image
    encoder = StripEncoder(frame_image, frame_data, frame_stride, depth)
    strips, blobs, expected = [], [], []
    w, h = frame_image.size
    for index, (args, options) in enumerate(cases):
        top, size = (index * 97) % (h - 256), 256
        left, right = (0, w) if index % 3 else (w - 40, w)
        strips.append([top, size, encoder.add(left, top, right, size, *args, **options), left, right - left, None])
        expected.append(encode_strip(frame_image.crop((left, top, right, top + size)), *args, **options))
    encoder.finish(strips, blobs)
    assert len(blobs) == len(cases)
    for (args, options), entry, blob, (want, want_mime) in zip(cases, strips, blobs, expected):
        assert entry[2] == len(blob) and entry[5] == want_mime, (args, options)
        if want_mime == 'image/png':
            assert blob == want, 'lossless path changed'
        got, ref = decoded(blob), decoded(want)
        assert got.shape == ref.shape, (args, options, got.shape, ref.shape)
        diff = np.abs(got - ref).mean()
        assert diff < 1.5, (depth, args, options, diff)
        ratio = len(blob) / len(want)
        assert .85 < ratio < 1.15, (depth, args, options, ratio)
    print(f'depth {depth}: {len(cases)} profiles match (order, mime, picture, size)')

# Without simplejpeg the encoder must fall back to the original path.
namespace['_simplejpeg'] = None
fallback = StripEncoder(image, data, stride, 4)
strips, blobs = [[0, 256, fallback.add(0, 0, width, 256, False, False, 'clear', False), 0, width, None]], []
fallback.finish(strips, blobs)
assert blobs[0] == encode_strip(image.crop((0, 0, width, 256)), False, False, 'clear', False)[0]
print('fallback without simplejpeg is byte-identical to encode_strip')
