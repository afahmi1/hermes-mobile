"""Flatten a draw-icons source SVG into one filled path for the Xcode asset catalog.

Usage: flatten.py <source.svg> <stroke> <out.svg>   (normally run by sync.sh)
Strokes get round caps and joins, silhouettes are filled, and details are cut out of the fill (filled
twins). Xcode's SVG renderer then sees a single plain path: no strokes, masks or currentColor.
Needs picosvg (pip install picosvg), which brings skia-pathops."""
import sys, re
from lxml import etree
from picosvg.svg_types import SVGPath, SVGCircle, SVGRect, SVGLine, SVGPolyline, SVGPolygon, SVGEllipse
from picosvg import svg_pathops as po

src, width, out = sys.argv[1], float(sys.argv[2]), sys.argv[3]
root = etree.parse(src).getroot()
kinds = {'path': SVGPath, 'circle': SVGCircle, 'rect': SVGRect, 'line': SVGLine,
         'polyline': SVGPolyline, 'polygon': SVGPolygon, 'ellipse': SVGEllipse}
ink, cut = [], []
for el in root:
    tag = etree.QName(el).localname
    if tag not in kinds: continue
    role = el.get('data-role')
    attrs = {k: v for k, v in el.attrib.items() if not k.startswith('data-')}
    shape = kinds[tag].from_element(etree.Element(tag, attrs)) if hasattr(kinds[tag], 'from_element') else kinds[tag](**attrs)
    cmds = list(shape.as_path().as_cmd_seq())
    stroked = list(po.stroke(cmds, 'round', 'round', width, 4, 0.05))
    if role == 'silhouette':
        ink.append(cmds); ink.append(stroked)
    elif role == 'detail':
        cut.append(stroked)
    else:
        ink.append(stroked)
body = list(po.union(ink, ['nonzero'] * len(ink)))
if cut:
    cutu = list(po.union(cut, ['nonzero'] * len(cut)))
    body = list(po.difference([body, cutu], ['nonzero', 'nonzero']))
d = SVGPath.from_commands(body).round_floats(3).d
open(out, 'w').write(f'<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24"><path fill="#000000" d="{d}"/></svg>\n')
