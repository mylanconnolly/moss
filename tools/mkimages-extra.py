#!/usr/bin/env python3
# tools/mkimages-extra.py — the JPEG corpus entries ImageMagick does not
# make the way browsers read them (tools/mkimages.sh makes the rest):
# an Adobe CMYK file (inks stored inverted) and EXIF orientations, each
# with its .rgba reference as a browser shows it — the inverted inks
# multiplied (R = C·K / 255 of the stored values, as libjpeg-turbo and
# Chrome do) and the picture turned as `image-orientation: from-image`
# says. Run from the repo root with Python's PIL:
#   python3 tools/mkimages-extra.py tools/testdata/images
import os
import sys
from PIL import Image, ImageOps

out = sys.argv[1]
src = Image.new('RGB', (23, 17))
for y in range(17):
    for x in range(23):
        src.putpixel((x, y), (x * 11, y * 15, 255 - x * 5 - y * 4))


def ref(name, im):
    im = im.convert('RGBA')
    open(os.path.join(out, name + '.rgba'), 'wb').write(im.tobytes())
    open(os.path.join(out, name + '.txt'), 'w').write('%d %d\n' % im.size)


# CMYK: PIL writes Adobe's APP14 and inverted inks; it reads them back
# as true CMYK, from which the multiplied RGB is the browser's.
cmyk = src.convert('CMYK')
cmyk.save(os.path.join(out, 'cmyk.jpg'), quality=95)
back = Image.open(os.path.join(out, 'cmyk.jpg'))
back.load()
rgb = Image.new('RGB', back.size)
for y in range(back.size[1]):
    for x in range(back.size[0]):
        c, m, ye, k = back.getpixel((x, y))
        rgb.putpixel((x, y), tuple(round((255 - v) * (255 - k) / 255) for v in (c, m, ye)))
ref('cmyk', rgb)

# EXIF orientation 6 (the first row is the right column) and 3 (turned
# half round): the reference is the decoded picture turned.
for o in (3, 6):
    name = 'exif%d' % o
    exif = Image.Exif()
    exif[0x0112] = o
    src.save(os.path.join(out, name + '.jpg'), quality=95, exif=exif.tobytes())
    im = Image.open(os.path.join(out, name + '.jpg'))
    im.load()
    ref(name, ImageOps.exif_transpose(im))
