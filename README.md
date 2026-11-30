# Pixe

```
 ┌─┬─┬─┐
 │░│█│░│  P I X E
 │█│░│█│  GPU-accelerated image viewer for macOS
 └─┴─┴─┘
```

> [!NOTE]
> **v2 is under active development.** Pixe is being rewritten in Odin on SDL3 and SDL_GPU so it can run on Linux and Windows as well as macOS. macOS comes first. Progress is tracked in [#27](https://github.com/riadafridishibly/pixe/issues/27). The Swift app is still the working version, and everything after the v2 section documents it.

A fast, GPU-accelerated image viewer for macOS built with Swift and Metal.

Pixe handles thousands of images efficiently with smart memory management, thumbnail caching, and two viewing modes — a grid browser and a full image viewer.

## v2 (Odin rewrite)

The rewrite lives in `src/` and builds with `build.sh`; the Swift sources in `Sources/` are untouched and still build with `swift build`. The plan, stack decisions and benchmarks are in [#27](https://github.com/riadafridishibly/pixe/issues/27).

| | |
|---|---|
| Language | [Odin](https://odin-lang.org) |
| Windows, input, dialogs | SDL3 |
| Rendering | SDL_GPU (Metal now; Vulkan and D3D12 later) |
| JPEG | libjpeg-turbo, with DCT-scaled decode for thumbnails |
| Color | lcms2 reads embedded ICC profiles; the quad shader converts them to sRGB (lcms2 on the CPU for the rare LUT-based ones) |
| Other formats | libpng, ImageIO / libheif for HEIC, flashraw for RAW, SDL3_image for the rest (planned) |
| UI | Clay for layout, existing shaders for drawing (planned) |

### Status

- [x] **Phase 0, spike** (#29): SDL3 window, Metal quad renderer with mipmaps, turbojpeg decode on a worker pool straight into GPU staging buffers, and the momentum swipe strip ported from the Swift app. macOS trackpad scroll phases come from an NSEvent monitor because SDL3 drops them.
- [x] **Library scan**: the window opens right away and shows live progress while folders are walked recursively on four threads (`readdir` file types, no per-file `stat`). Paths are kept as a folder table plus file names. A single image argument opens immediately while its folder is read.
- [x] **Zoom, pan, rotate and EXIF orientation** (#33): orientation and rotation are applied in the shader. Zooming past the decoded size loads the current image at full size (up to 16384 px).
- [ ] Phase 1, viewer: ICC color management
- [ ] Phase 2, feed and caches: thumbnail grid with folder sections, disk cache, SQLite metadata
- [ ] Phase 3, formats: HEIC, RAW, animation, WebP/AVIF
- [ ] Phase 4, remote and UI: SSH browsing, info bar and window, file dialog, multiple windows
- [ ] Phase 5, ship: Windows build, packaging, CI

Only JPEG is supported so far.

### Build and run

```bash
brew install odin sdl3 jpeg-turbo little-cms2
./build.sh                       # release build -> build/pixe
./build.sh debug                 # debug build with SDL_GPU validation
./build.sh test                  # package tests
./build.sh run ~/Pictures/trip   # build, then open a folder
```

Folders are scanned recursively. Hidden files and folders are skipped, and symlinks to folders are not followed.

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
| `→` `l` / `←` `h` | Next / previous image; pan when zoomed |
| `↑` `k` / `↓` `j` | Pan when zoomed |
| `Space` / `Backspace` | Next / previous image |
| `Esc` / `q` | Quit |

Options:

| Flag | Description |
|---|---|
| `--no-recursive` | Read only the top level of each folder |
| `--strip-gap=PTS` | Gap between images while swiping (default 20) |
| `--stats` | Print scan time and list memory, decode and upload times per image, and frame timing per animation |
| `--bench-thumbs DIR...` | Decode every JPEG under the folders at thumbnail size and report throughput. No window needed |
| `--size=N` | Thumbnail size for `--bench-thumbs` (default 512) |
| `--threads=N` | Worker threads for `--bench-thumbs` (default: cores - 1) |

On Linux, only `--bench-thumbs` works for now. Point `PIXE_PREFIX` at a prefix with SDL3, libjpeg-turbo and lcms2 built into it, and run `$(odin root)/vendor/stb/src/build_stb.sh` once: the text renderer uses stb_truetype, which Odin ships as source there.

---

## Features

- **Justified row-based thumbnail grid** — images keep their aspect ratio, packed into rows like a photo gallery
- **Animated selection effects** — rainbow glow border and TV-static morph on the selected thumbnail
- **Full image viewer** with zoom, pan, and prefetching
- **RAW support** — ARW, CR2, CR3, NEF, RAF, ORF, RW2, DNG, PEF, SRW, X3F (instant embedded preview, full decode in background)
- **Display-resolution aware loading** — images downsampled to viewport size to keep memory bounded
- **LRU thumbnail cache** with optional disk persistence (`~/.cache/pixe/thumbs/`)
- **Remote browsing over SSH** — `pixe host:/photos` lists and views images on any machine you can `ssh` to
- **Shuffle & slideshow** — randomize order (`s`), auto-advance images (`a`)
- **Metal rendering** — no Core Image, no MTKTextureLoader, direct texture uploads

## Requirements

- macOS 13+ (Ventura)
- Xcode 15+ / Swift 6.0 toolchain

## Installation

### Using Make

```bash
git clone https://github.com/riadafridishibly/pixe.git
cd pixe
make install
```

This builds a release binary and installs it to `/usr/local/bin/pixe`. To install to a different location:

```bash
make install PREFIX=$HOME/.local
```

### Manual

```bash
git clone https://github.com/riadafridishibly/pixe.git
cd pixe
swift build -c release
cp .build/release/pixe /usr/local/bin/
```

### Uninstall

```bash
make uninstall
```

## Usage

```
pixe [options] <image|directory> ...
```

### Options

| Flag | Description |
|---|---|
| `--thumb-dir <path>` | Thumbnail cache directory (default: `~/.cache/pixe/thumbs`) |
| `--thumb-size <int>` | Max thumbnail size in pixels (default: 256) |
| `--min-size <pixels>` | Skip images smaller than `<pixels>` on longest side |
| `--min-width <px>` | Skip images narrower than `<px>` |
| `--min-height <px>` | Skip images shorter than `<px>` |
| `--max-width <px>` | Skip images wider than `<px>` |
| `--max-height <px>` | Skip images taller than `<px>` |
| `--no-cache` | Disable disk thumbnail cache |
| `--walker <strategy>` | Traversal strategy: `auto`, `fd`, `readdir`, `foundation` |
| `--sort <mode>` | Sort mode: `name`, `chrono`, `reverse-chrono`, `mtime`, `reverse-mtime` |
| `--chrono` | Shortcut for `--sort chrono` |
| `--reverse-chrono` | Shortcut for `--sort reverse-chrono` |
| `--mtime` | Shortcut for `--sort mtime` |
| `--reverse-mtime` | Shortcut for `--sort reverse-mtime` |
| `--include <exts>` | Only show these extensions (e.g. `jpg,png`) |
| `--exclude <exts>` | Hide these extensions (last one wins if both `--include` and `--exclude` are set) |
| `--exclude-dir <dirs>` | Skip directories by name or path (e.g. `node_modules,~/Photos/Trash`) |
| `--gap <points>` | Gap between thumbnails in points (default: 2, min: 0) |
| `--selection-effect <name>` | Selection border style: `rainbow`, `glow`, `solid` (default: rainbow) |
| `--strip` | Show neighboring images in image view (infinite strip) |
| `--strip-gap <points>` | Gap between images in strip view (default: 20, min: 0) |
| `--shuffle` | Start with images in random order |
| `--autoplay` | Start slideshow (auto-advance images) |
| `--autoplay-interval <sec>` | Slideshow interval in seconds (default: 3) |
| `--config <path>` | Config file path (default: `~/.config/pixe/config`, `NONE` to skip) |
| `--quiet` | Suppress startup config message |
| `--warm-cache` | Pre-populate thumbnail/metadata cache headlessly and exit |
| `--clean-thumbs` | Delete thumbnail cache and exit |
| `--debug-mem` | Enable memory profiler event logging to stderr |
| `-v, --version` | Show version |
| `-h, --help` | Show help |

SVG and PDF files are excluded by default.

### Config file

Pixe reads defaults from `~/.config/pixe/config`. Each non-empty, non-comment line is a flag:

```
# Skip common build/dependency directories
--exclude-dir=node_modules
--exclude-dir=build
--exclude-dir="~/Library/Application Support/"

--sort=chrono
--thumb-size=512
```

CLI arguments override config file values for single-value flags (`--sort`, `--walker`, etc.) and combine with config for accumulating flags (`--exclude-dir`). Use `--quiet` to suppress the startup message that shows which config is active.

### Examples

```bash
pixe ~/Pictures/vacation       # Browse a directory
pixe photo.jpg                 # View a single image
pixe *.jpg                     # View matching files
pixe --include=jpg,png ~/mixed # Only JPG and PNG
pixe --chrono ~/Pictures       # Oldest to newest by EXIF capture date
pixe --reverse-chrono ~/Pictures # Newest to oldest by EXIF capture date
pixe --mtime ~/Pictures        # Oldest to newest by file modification time
pixe --reverse-mtime ~/Pictures # Newest to oldest by file modification time
pixe --min-width 1920 ~/Photos  # Only images at least 1920px wide
pixe --max-height 1080 ~/Photos # Only images at most 1080px tall
pixe --exclude-dir=node_modules ~/project # Skip node_modules directories
pixe --no-cache ~/project      # Skip disk cache
pixe --warm-cache ~/Pictures   # Pre-populate cache headlessly
pixe --shuffle ~/Pictures     # Browse in random order
pixe --autoplay ~/Pictures    # Slideshow with 3s interval
pixe --autoplay-interval 5 ~/Pictures # Slideshow with 5s interval
pixe nas:/srv/photos           # Browse a directory over SSH
pixe me@nas:Pictures/2024      # Path relative to the remote home
pixe ssh://me@nas:2222/photos  # Non-default port
```

### Remote images (SSH)

A `[user@]host:path` or `ssh://[user@]host[:port]/path` argument is read over
SSH. pixe runs the `ssh` on your `PATH`, so `~/.ssh/config` aliases, keys,
ssh-agent and ProxyJump all work. One shared connection is opened per host
(ControlMaster) and closed when pixe exits.

- Password and host-key prompts appear in the terminal you started pixe
  from. When pixe has no terminal, only key or agent authentication works.
- Remote listing uses `find`, which every Unix host has. With GNU find
  (Linux), modification time and size come from the same pass; on BSD or
  busybox hosts they are unknown, so `--mtime` sorting falls back to name
  order and downloaded files are reused only within one run.
- Images are downloaded on demand into `~/.cache/pixe/remote/` (capped at
  2 GB, least recently used removed first). Thumbnails go through the normal
  thumbnail cache, so a second visit is fast.
- Delete and Reveal in Finder are disabled for remote images.

## Controls

### Thumbnail Mode

| Key | Action |
|---|---|
| `h` `j` `k` `l` / Arrow keys | Navigate grid |
| `Enter` | Open selected image |
| `g` / `G` | Jump to first / last |
| `n` / `p` | Page down / up |
| `Space` / Scroll | Page down / scroll |
| `+` `-` `0` | Thumbnail zoom in / out / reset |
| `/` then type | Search by filename prefix (`Enter` keep, `Esc` cancel/restore) |
| `d` | Delete image (move to trash) |
| `o` | Reveal in Finder |
| `s` | Toggle shuffle (randomize order) |
| `b` | Cycle selection effect (rainbow → glow → solid) |
| `v` | Cycle morph effect |
| `y` | Copy image to clipboard |
| `Y` | Copy image path to clipboard |
| `I` | Ignore current folder (hide all images from this directory) |
| `i` | Toggle image info |
| `f` | Toggle fullscreen |
| `m` | Memory profiler |
| `q` | Quit |

### Image Mode

| Key | Action |
|---|---|
| `h` `l` / `n` `Space` / `p` | Next / previous image |
| `h` `j` `k` `l` | Pan left / down / up / right (when zoomed) |
| Arrow keys | Next / previous image |
| `+` `-` `0` | Zoom in / out / fit |
| `r` | Rotate 90° clockwise (transient) |
| Pinch / scroll | Zoom |
| Two-finger swipe left / right | Next / previous image |
| Two-finger drag | Pan (when zoomed) |
| `g` / `G` | First / last image |
| `d` | Delete image (move to trash) |
| `o` | Reveal in Finder |
| `s` | Toggle shuffle (randomize order) |
| `a` | Toggle autoplay (slideshow) |
| `y` | Copy image to clipboard |
| `Y` | Copy image path to clipboard |
| `I` | Ignore current folder (hide all images from this directory) |
| `i` | Toggle image info |
| `f` | Toggle fullscreen |
| `m` | Memory profiler |
| `Enter` / `Escape` / `q` | Back to thumbnails |
