# SPDX-License-Identifier: GPL-3.0-or-later
"""Generates the Fabianus logo files in this folder.

Writes every SVG, then renders the PNGs with headless Chrome and builds
favicon.ico with Pillow:

    python media/make_logo.py [path-to-chrome]
"""
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SPDX = '<!-- SPDX-License-Identifier: GPL-3.0-or-later -->\n'

# The mark, centred on the origin: a solid block (the kernel), a hollow block
# (user space) and the line between them that nothing crosses without a
# capability.  The line runs parallel to the blocks' slanted sides.
SOLID = [(-175, -280), (105, -280), (15, 280), (-265, 280)]
HOLLOW = [(-15, -280), (265, -280), (175, 280), (-105, 280)]
SLOPE = 90 / 560


def pts(p):
    return ' '.join(f'{x:g},{y:g}' for x, y in p)


def line(shift=0, reach=330):
    x0 = 55 + shift
    return (x0, -reach), (x0 - 2 * reach * SLOPE, reach)


DEFS = '''<defs>
  <linearGradient id="gold" x1="0" y1="0" x2="1" y2="1">
    <stop offset="0" stop-color="#fef08a"/><stop offset="0.5" stop-color="#f59e0b"/><stop offset="1" stop-color="#b45309"/>
  </linearGradient>
  <linearGradient id="golddeep" x1="0" y1="0" x2="1" y2="1">
    <stop offset="0" stop-color="#fbbf24"/><stop offset="0.55" stop-color="#d97706"/><stop offset="1" stop-color="#92400e"/>
  </linearGradient>
  <radialGradient id="night" cx="0.5" cy="0.45" r="0.7">
    <stop offset="0" stop-color="#1b1f4a"/><stop offset="1" stop-color="#05060f"/>
  </radialGradient>
  <filter id="halo" x="-50%" y="-50%" width="200%" height="200%">
    <feGaussianBlur stdDeviation="30" result="b"/>
    <feMerge><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge>
  </filter>
  <filter id="beam" x="-50%" y="-50%" width="200%" height="200%">
    <feGaussianBlur stdDeviation="14" result="b"/>
    <feMerge><feMergeNode in="b"/><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge>
  </filter>
</defs>'''


def mark(style, stroke=12, beam=12, shift=0, reach=330):
    (ax, ay), (bx, by) = line(shift, reach)
    ln = f'x1="{ax:g}" y1="{ay:g}" x2="{bx:g}" y2="{by:g}" stroke-width="{beam}" stroke-linecap="round"'
    if style == 'dark':
        return (f'<polygon points="{pts(SOLID)}" fill="url(#gold)" filter="url(#halo)"/>'
                f'<polygon points="{pts(HOLLOW)}" fill="#0b0f1f" stroke="url(#gold)" stroke-width="{stroke}"/>'
                f'<line {ln} stroke="#fff7d6" filter="url(#beam)"/>')
    if style == 'flat':  # no glow: favicon and small sizes
        return (f'<polygon points="{pts(SOLID)}" fill="url(#gold)"/>'
                f'<polygon points="{pts(HOLLOW)}" fill="#0b0f1f" stroke="url(#gold)" stroke-width="{stroke}"/>'
                f'<line {ln} stroke="#fff7d6"/>')
    if style == 'light':
        return (f'<polygon points="{pts(SOLID)}" fill="url(#golddeep)"/>'
                f'<polygon points="{pts(HOLLOW)}" fill="#ffffff" stroke="url(#golddeep)" stroke-width="{stroke}"/>'
                f'<line {ln} stroke="#0f172a"/>')
    # One ink on a transparent background: the hollow block is cut out of the
    # solid one with a small gap so the two shapes stay apart.
    ink = style
    gap = stroke + 36
    return (f'<mask id="cut" maskUnits="userSpaceOnUse" x="-600" y="-600" width="1200" height="1200">'
            f'<rect x="-600" y="-600" width="1200" height="1200" fill="#fff"/>'
            f'<polygon points="{pts(HOLLOW)}" fill="#000" stroke="#000" stroke-width="{gap}"/></mask>'
            f'<polygon points="{pts(SOLID)}" fill="{ink}" mask="url(#cut)"/>'
            f'<polygon points="{pts(HOLLOW)}" fill="none" stroke="{ink}" stroke-width="{stroke}"/>'
            f'<line {ln} stroke="{ink}"/>')


def word(x, y, size, fill, anchor='middle', spacing=None):
    sp = spacing if spacing is not None else size * 0.34
    return (f'<text x="{x}" y="{y}" text-anchor="{anchor}" font-family="Segoe UI, Helvetica, Arial, sans-serif" '
            f'font-weight="600" font-size="{size}" letter-spacing="{sp:g}" fill="{fill}">FABIANUS</text>')


def svg(w, h, body, bg=None):
    back = f'<rect width="{w}" height="{h}" fill="{bg}"/>' if bg else ''
    return (SPDX + f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}">\n'
            f'{DEFS}\n{back}\n{body}\n</svg>\n')


def place(m, cx, cy, s):
    return f'<g transform="translate({cx:g} {cy:g}) scale({s:g})">{m}</g>'


TAGLINE = ('<text x="{x}" y="{y}" font-family="Segoe UI, Helvetica, Arial, sans-serif" font-size="{s}" '
           'fill="{c}">A verified RISC-V kernel</text>')

FILES = {
    # Square logo with the name, for profiles and documents.
    'logo-dark.svg': (1024, 1024, svg(1024, 1024, place(mark('dark'), 512, 440, 0.9)
                                      + word(512, 905, 72, '#e2e8f0'), 'url(#night)')),
    'logo-light.svg': (1024, 1024, svg(1024, 1024, place(mark('light', 14, 14), 512, 440, 0.9)
                                       + word(512, 905, 72, '#0f172a'), '#ffffff')),
    # The mark alone on a transparent background.
    'mark.svg': (1024, 1024, svg(1024, 1024, place(mark('dark'), 512, 512, 1.15))),
    'mark-black.svg': (1024, 1024, svg(1024, 1024, place(mark('#0f172a', 16, 16), 512, 512, 1.25))),
    'mark-white.svg': (1024, 1024, svg(1024, 1024, place(mark('#ffffff', 16, 16), 512, 512, 1.25))),
    # Small sizes: no glow, thicker lines, dark tile so it reads on any tab.
    'favicon.svg': (512, 512, svg(512, 512, '<rect width="512" height="512" rx="112" fill="#0b0f1f"/>'
                                  + place(mark('flat', 56, 52, shift=26, reach=290), 256, 256, 0.7))),
    # README header, wide, one per colour scheme.
    'header-dark.svg': (1200, 300, svg(1200, 300, place(mark('dark'), 300, 150, 0.32)
                                       + word(420, 185, 104, '#e2e8f0', 'start', 22))),
    'header-light.svg': (1200, 300, svg(1200, 300, place(mark('light', 16, 16), 300, 150, 0.32)
                                        + word(420, 185, 104, '#0f172a', 'start', 22))),
    # GitHub social preview (1280x640).
    'banner.svg': (1280, 640, svg(1280, 640, place(mark('dark'), 360, 320, 0.62)
                                  + word(590, 335, 96, '#e2e8f0', 'start', 14)
                                  + TAGLINE.format(x=594, y=400, s=36, c='#94a3b8'), 'url(#night)')),
}


def main():
    chrome = sys.argv[1] if len(sys.argv) > 1 else r'C:\Program Files\Google\Chrome\Application\chrome.exe'
    for name, (_, _, text) in FILES.items():
        with open(os.path.join(HERE, name), 'w', encoding='utf-8', newline='\n') as f:
            f.write(text)
    with tempfile.TemporaryDirectory() as prof:
        for name, (w, h, _) in FILES.items():
            png = os.path.join(HERE, name[:-4] + '.png')
            subprocess.run([chrome, '--headless=new', '--disable-gpu', '--hide-scrollbars',
                            '--default-background-color=00000000', f'--user-data-dir={prof}',
                            f'--window-size={w},{h}', f'--screenshot={png}',
                            'file:///' + os.path.join(HERE, name).replace('\\', '/')],
                           check=True, capture_output=True)
    from PIL import Image
    big = Image.open(os.path.join(HERE, 'favicon.png')).convert('RGBA')
    for n in (192, 32, 16):
        big.resize((n, n), Image.LANCZOS).save(os.path.join(HERE, f'favicon-{n}.png'))
    big.save(os.path.join(HERE, 'favicon.ico'), sizes=[(16, 16), (32, 32), (48, 48), (64, 64)])
    print('ok')


if __name__ == '__main__':
    main()
