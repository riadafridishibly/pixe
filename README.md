<div align="center">

<img src="assets/icon/pixe.svg" width="128" alt="Pixe icon: a pixel-art P">

# Pixe

A fast image viewer with a justified thumbnail grid and a momentum swipe strip, written in [Odin](https://odin-lang.org) on SDL3 and SDL_GPU.

</div>

> [!NOTE]
> **Pixe is under active development.** macOS comes first; Linux and Windows will follow. There are no prebuilt releases yet, so you build it from source. Progress is tracked in [#27](https://github.com/riadafridishibly/pixe/issues/27).
>
> This is v2, a rewrite. The original Swift and Metal app was never released and is kept on the [`main`](https://github.com/riadafridishibly/pixe/tree/main) branch for reference.

JPEG, PNG, GIF and WebP are supported (animated GIFs and WebPs play in image mode, and in the grid while the pointer is over them), HEIC/HEIF and JPEG 2000 on macOS, and RAW files: DNG, ARW, CR2, NEF and NRW. The grid shows a RAW file through its embedded preview. In image mode it is developed from the sensor data when it is shown larger than its preview, which takes a fraction of a second; the preview shows until then. A RAW file next to a JPEG of the same name shows once, as the JPEG with a RAW badge, and a `JPEG | RAW` switch in image mode chooses which one you see.

## Install (macOS)

Pixe needs a Mac with Metal (any Mac from the last decade) and [Homebrew](https://brew.sh).

```bash
brew install odin sdl3 jpeg-turbo libpng webp little-cms2 zig cmake nasm
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh   # Rust, if you don't have it
git clone https://github.com/riadafridishibly/pixe.git
cd pixe
./build.sh install
```

This builds a release binary and copies it to `~/.local/bin/pixe`. To install somewhere else, pass the folder:

```bash
./build.sh install /usr/local/bin   # may need sudo
```

If `~/.local/bin` isn't on your `PATH`, add it to your shell's config, for example `fish_add_path ~/.local/bin` in fish, or `export PATH="$HOME/.local/bin:$PATH"` in `~/.zshrc`.

Rust builds [flashraw](https://github.com/ybouane/flashraw), the RAW decoder, which is linked into the binary; the first build takes about a minute. The binary links SDL3, libjpeg-turbo, libpng, libwebp and lcms2 from Homebrew, so keep those installed. If pixe stops starting after a `brew upgrade`, run `./build.sh install` again.

### Update

```bash
cd pixe
git pull
./build.sh install
```

### Uninstall

```bash
pixe --clean-cache             # optional: delete the cache first
./build.sh uninstall           # or: ./build.sh uninstall /usr/local/bin
```

The cache lives in `~/Library/Caches/pixe`.

### Linux and Windows

Not usable yet. On Linux only `--bench-thumbs` works: point `PIXE_PREFIX` at a prefix with SDL3, libjpeg-turbo, libpng, libwebp and lcms2 built into it, and run `$(odin root)/vendor/stb/src/build_stb.sh` once, because the text renderer uses stb_truetype, which Odin ships as source. Windows has not been tried.

## Usage

```
pixe [options] <dir | image.jpg | images... | [user@]host:dir>
```

```bash
pixe ~/Pictures/trip            # browse a folder in the grid
pixe photo.jpg                  # open one image; its folder loads behind it
pixe --folders ~/Pictures       # group the grid by folder, with a header per folder
pixe --folder-view ~/Pictures   # browse one folder at a time, subfolders as tiles
pixe me@server:Pictures         # a folder on another machine, over ssh
```

The window opens right away and shows progress while folders are read. Folders are scanned recursively. Hidden files and folders are skipped unless `--hidden` is given, and symlinks to folders are not followed. Folders that hold dependencies or app resources rather than photos are skipped too, unless `--no-skip` is given: `node_modules`, `bower_components`, `__pycache__`, `site-packages`, `Pods`, `DerivedData`, Go's `pkg/mod`, and `.app`, `.framework`, `.bundle` and `.xcassets` folders. Cache folders marked with a [`CACHEDIR.TAG`](https://bford.info/cachedir/) are always skipped. A folder named on the command line is always scanned.

### Remote folders

`host:dir` lists a folder on a Linux machine (x86-64 or ARM64) over `ssh`, so your `~/.ssh/config`, keys and agent apply. A relative `dir` starts in your home folder there. Pixe copies a small helper, `pixe-remote`, to `~/.cache/pixe` on the host. The helper walks the folder there, which takes about as long as a local scan, and makes the grid's thumbnails there too, so only small thumbnail files cross the network, about 40 KB each. They go into the local disk cache, so a folder you've seen opens from the cache next time. One connection per host is kept open for ten minutes after pixe quits.

In image mode the helper sends a copy of each image sized to your screen, about 0.5–2 MB, for the image shown and three on each side. These aren't kept, so they are sent again on the next visit. A RAW file shows through its embedded preview.

This is early ([#57](https://github.com/riadafridishibly/pixe/issues/57)): zooming in doesn't go past that screen-sized copy, and the info drawer has no camera details for remote images.

The helper is built with zig, and the C libraries it links (libjpeg-turbo, libpng, zlib, libwebp, lcms2) with cmake, from source releases `build.sh` downloads once and checks against pinned SHA-256 hashes. nasm gives the x86-64 build its SIMD JPEG decoding. A pixe built without zig can't open remote folders.

### Options

| Flag | Description |
|---|---|
| `--no-recursive` | Read only the top level of each folder |
| `--hidden` | Also scan files and folders whose names start with `.` (`._` files from macOS are always skipped) |
| `--no-skip` | Also scan `node_modules`, `.app` bundles and the other dependency and app folders listed above (not `CACHEDIR.TAG` folders) |
| `--min-size=SIZE` | Leave out images smaller than `SIZE` bytes, such as icons; takes `k` and `m` (`20k`, `1m`). Images named on the command line still open |
| `-j N` | Threads that scan folders (default: one per core, up to 16) |
| `--thumb-size=PTS` | Thumbnail row height (default 200) |
| `--folders` | Group thumbnails by folder, with a header for each |
| `--folder-view` | Start in the folder view (`b` in the grid) |
| `--full-path` | Start folder paths at the root, not at the opened folder |
| `--strip-gap=PTS` | Gap between images while swiping (default 20) |
| `--stats` | Print scan, decode and frame timing to stderr |
| `--bench-thumbs DIR...` | Decode every image under the folders at thumbnail size and report throughput. No window needed |
| `--size=N` | Thumbnail size for `--bench-thumbs` (default 512) |
| `--threads=N` | Worker threads for `--bench-thumbs` (default: cores - 1) |

Image sizes and thumbnails are cached on disk between launches:

| Flag | Description |
|---|---|
| `--no-cache` | Don't read or write the cache |
| `--cache-dir=PATH` | Where it lives (default `~/Library/Caches/pixe`) |
| `--cache-thumb-px=N` | Short side of stored thumbnails, in pixels (default 400) |
| `--cache-quality=N` | JPEG quality of stored thumbnails, 50–95 (default 85) |
| `--cache-limit=GB` | Drop the folders unused longest beyond this (default 5) |
| `--clean-cache` | Delete the cache and exit |

### Grid

| Input | Action |
|---|---|
| Arrow keys, `h` `j` `k` `l` | Move the selection |
| `n` `Page Down` / `p` `Page Up` | Page down / up |
| `g` `Home` / `G` `End` | First / last image |
| `Enter` | Open the selected image |
| Click | Open the image or folder. A double click opens it once |
| Scroll, two-finger swipe | Scroll, with momentum |
| `+` / `-` / `0`, pinch | Larger / smaller / default thumbnails |
| `Shift` + `F` | Folder headers on / off |
| `b` | Folder view on / off: one folder at a time, its subfolders as tiles, a clickable path on top |
| `Enter`, `Cmd` + `↓` | Folder view: open the selected folder or image |
| `Esc`, `Backspace`, `Cmd` + `↑`, click a path segment | Folder view: up a folder (`Esc` does nothing outside it) |
| `f` | Fullscreen on / off |
| `q` | Quit |

### Image

| Input | Action |
|---|---|
| Two-finger swipe | Move through images with momentum; pans when zoomed |
| Pinch, `Cmd` + scroll | Zoom around the pointer (`Ctrl` + scroll also works). A pinch that ends below fit, or less than 15% above it, springs back to fit |
| Two-finger double-tap, double-click | Zoom in on the pointer; again to go back to fit |
| Mouse wheel | Next / previous image; pans when zoomed (`Shift` for sideways) |
| Drag | Pan when zoomed |
| `+` / `-` | Zoom in / out |
| `0` / `1` | Fit to window / actual pixels |
| `r` / `R` | Rotate 90° clockwise / counter-clockwise |
| `Tab`, click the switch | RAW+JPEG pairs: show the JPEG or the developed RAW. Starts on JPEG, unless a RAW file was opened on its own, and holds while moving between images. A lone RAW file is developed once it is shown larger than its preview (at fit, when the preview is smaller than the window), or always while the switch is on RAW |
| Click the sliders button | RAW files: change how they are developed, for viewing only. Exposure (−3 to +3 EV, developed again while you drag), white balance (as shot, auto, daylight) and highlights (clip, blend, rebuild). The settings apply to every RAW file until reset or quit, and nothing is written to the files. `Esc` closes the panel |
| `→` `l` / `←` `h` | Next / previous image; pan when zoomed |
| `↑` `k` / `↓` `j` | Pan when zoomed |
| `Space` / `Backspace` | Next / previous image |
| `Cmd` + `C` / `Cmd` + `Option` + `C` | Copy the image (decoded at full size, upright, with its color profile) / copy its path. Also buttons in the info drawer |
| `i`, click (i) | Info drawer: file name, folder, size, date, type, color, and from the EXIF the camera, lens, exposure, date taken and location (open it in Google Maps, or copy the link). `Esc` closes it |
| `f` | Fullscreen on / off |
| `Enter`, `Esc` / `q`, click Library | Back to the grid. `q` quits when there is no grid yet: while folders are still being read, or when only one image was opened. `Esc` never quits |

The buttons show when the mouse moves and fade after it rests for two seconds.

### Command palette

| Input | Action |
|---|---|
| `Cmd` + `P` | Search photos and folders by name. `Enter` opens a photo, or shows a folder in the folder view |
| `Cmd` + `Shift` + `P`, or `>` in an empty search | Commands that apply right now, with their shortcuts. `Backspace` in an empty field goes back to search |
| `↑` `↓`, `Ctrl` + `P` / `Ctrl` + `N` | Choose |
| `Enter`, click | Open or run |
| `Esc`, click outside | Close |

`Ctrl` + `P` and `Ctrl` + `Shift` + `P` also open it; once it's open, `Ctrl` + `P` moves up. Matching is fuzzy and scored like fzf: the typed letters in order, ranked higher when they run together or start a word. Photos match by name, folders by path.

## Development

```bash
./build.sh                       # release build -> build/pixe
./build.sh debug                 # debug build with SDL_GPU validation
./build.sh test                  # package tests
./build.sh run ~/Pictures/trip   # build, then open a folder
./build.sh --parallel run ~/Pictures/trip   # same, codegen on all cores: ~2 s instead of ~11 s, less optimised
./build.sh -v                    # print each step's command, why it runs or is skipped, and its time
```

| | |
|---|---|
| Language | [Odin](https://odin-lang.org) |
| Windows, input | SDL3 |
| Rendering | SDL_GPU (Metal now; Vulkan and D3D12 later) |
| JPEG | libjpeg-turbo, with DCT-scaled decode for thumbnails |
| PNG | libpng's simplified API. It has no scaled decode, so a PNG larger than needed is decoded at full size and shrunk on the CPU with stb_image_resize2. The ICC profile and EXIF orientation come from our own walk over the chunks. Transparent pixels show the window's background, in thumbnails too |
| GIF | Our own decoder in `src/decode/gif.odin`: LZW and frame compositing, with disposal handled as browsers do. Like a PNG, a large GIF is decoded at full size and shrunk on the CPU. In image mode the current GIF plays, and in the grid the one under the pointer: frames are decoded one ahead on the loader's threads, only the area that changed is uploaded, and the app wakes when a frame is due rather than redrawing every refresh. Delays of 0 or 10 ms show for 100 ms, as in browsers; it loops forever and pauses while the window is hidden |
| WebP | libwebp. Its scaled decode makes thumbnails: no faster than a full decode, but without a full-size buffer. Large images decode with libwebp's second thread, 1.2-1.5x faster than with one. That is also 1.1-2x faster than ImageIO, which gave identical pixels in our comparison. Animations play like GIFs, composited by libwebp's WebPAnimDecoder; each frame uploads the whole canvas. The ICC profile comes from our own walk over the RIFF chunks; EXIF isn't read |
| HEIC, JPEG 2000 | ImageIO, macOS only for now. Its scaled decode makes thumbnails; pixels come out in the image's own color space with its ICC profile, so they are converted like a JPEG's. ImageIO decodes one HEIC at a time per process, about 25 a second on an M3 |
| RAW | Our own TIFF walker finds the largest embedded JPEG preview, which libjpeg-turbo decodes. [flashraw](https://github.com/ybouane/flashraw) (Rust, through its C API) develops the sensor data; it is pinned to one commit, with every crate under it locked in `third_party/flashraw/Cargo.lock` |
| Color | lcms2 reads embedded ICC profiles; the quad shader converts them to sRGB (lcms2 on the CPU for the rare LUT-based ones) |
| Cache | SQLite (image sizes, orientation) and JPEG thumbnails on disk |
| Text | fontstash, with the [Allo](https://github.com/joshpuckett/allo) font and [Lucide](https://lucide.dev) icons |
| Interface | [Clay](https://github.com/nicbarker/clay) lays out the image mode buttons and info drawer; `clay.h` v0.14 is copied into `third_party/clay` and compiled by `build.sh`, not linked from the prebuilt libraries its Odin bindings ship |
| App icon | `assets/icon/pixe.svg` and `pixe.png`, a 512 px render, both written by `python3 assets/icon/make_icon.py` (needs `rsvg-convert`). The binary embeds the PNG and sets it as the window icon, which macOS also shows in the Dock |

The plan, stack decisions and benchmarks are in [#27](https://github.com/riadafridishibly/pixe/issues/27).

## License

MIT. See [LICENSE](LICENSE). Allo is under the SIL Open Font License and Lucide under the ISC license; see `assets/fonts`. Clay is under the zlib license; see `third_party/clay`.
