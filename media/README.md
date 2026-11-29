# Fabianus logo

The mark is a solid block (the kernel) next to a hollow block (user space),
with a line of light between them: the boundary that nothing crosses without
a capability.

| File | Use |
|---|---|
| `logo-dark` / `logo-light` | Square logo with the name, 1024×1024 |
| `mark` | Mark only, transparent background, full colour |
| `mark-black` / `mark-white` | Mark only, one ink, for print and stamps |
| `header-dark` / `header-light` | Wide header for the README, 1200×300 |
| `banner` | GitHub social preview, 1280×640 |
| `favicon.svg`, `favicon.ico`, `favicon-*.png` | Icons; no glow, thicker lines |

Every file comes as SVG (the source) and PNG. The PNGs are rendered from the
SVGs; regenerate everything with:

```sh
python media/make_logo.py [path-to-chrome]
```

The SVGs that include the name use the system font (Segoe UI, falling back
to Helvetica or Arial), so the PNGs are the reference rendering.

Colours: gold `#fef08a` → `#f59e0b` → `#b45309`, night `#1b1f4a` → `#05060f`,
beam `#fff7d6`, ink `#0f172a`.

Licensed GPL-3.0-or-later, like the rest of the project.
