<div align="center">

<img src="assets/icon/pixe.svg" width="128" alt="Pixe icon: a pixel-art P">

# Pixe

A fast, GPU-accelerated image viewer, written in [Odin](https://odin-lang.org).

</div>

> [!NOTE]
> Early and in active development. macOS for now. Linux builds and runs, but isn't finished ([below](#linux)); Windows is planned ([#27](https://github.com/riadafridishibly/pixe/issues/27)). No releases yet: build from source.

## Why

- A better [sxiv](https://github.com/muennich/sxiv): keyboard-first and fast, with a modern grid and trackpad gestures.
- Point it at `~` and see every image on the machine in one infinite grid.

## Features

- Opens instantly; the grid fills while folders are scanned recursively
- Justified thumbnail grid with momentum scrolling and pinch to resize
- Folder headers, month headers (sorted by date), or a folder-at-a-time view
- Date scrubber down the right edge with a date sort: click or drag to jump to a month
- A bar over the grid with the folder, photo count, sort and view; click the sort or view to change it
- Swipe between images with momentum; pinch, zoom, pan, rotate
- Animated GIF and WebP, also on hover in the grid
- RAW: instant preview, full develop from sensor data, exposure / white balance / highlights panel
- RAW+JPEG pairs show once, with a switch
- Color managed: embedded ICC profiles converted on the GPU
- Remote folders over ssh; thumbnails are made on the host, and Move to Trash uses the host's trash
- Command palette with fuzzy search over photos, folders and commands
- Info drawer with EXIF: camera, lens, exposure, location
- Thumbnail cache on disk, so folders reopen instantly
- vim keys

## Formats

| Format | Notes |
|---|---|
| JPEG, PNG | |
| GIF, WebP | Animated too |
| HEIC/HEIF, JPEG 2000 | macOS only |
| RAW: DNG, ARW, CR2, NEF, NRW | Grid uses the embedded preview; image mode develops the sensor data |

## Install

Needs macOS and [Homebrew](https://brew.sh).

```bash
brew install odin sdl3 jpeg-turbo libpng webp little-cms2 zig cmake nasm
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh   # Rust, if missing
git clone https://github.com/riadafridishibly/pixe.git
cd pixe
./build.sh install          # -> ~/.local/bin/pixe
```

- Other location: `./build.sh install /usr/local/bin`
- Update: `git pull && ./build.sh install`
- Uninstall: `pixe --clean-cache && ./build.sh uninstall`
- Won't start after `brew upgrade`? Run `./build.sh install` again.

### Linux

`./build.sh` works there too, with SDL 3.4+, libjpeg-turbo 3+ and `glslc`. [`tools/linux/Dockerfile`](tools/linux/Dockerfile) lists the Debian sid packages. Missing so far: trash, HEIC, trackpad swipes, and Ctrl in place of `Cmd` (use Super).

## Usage

```bash
pixe ~/Pictures               # grid of every image under a folder
pixe photo.jpg                # one image; its folder loads behind it
pixe --folders ~/Pictures     # grid with a header per folder
pixe --folder-view ~/Pictures # one folder at a time
pixe me@server:Pictures       # remote folder over ssh
```

Skipped while scanning: hidden files (`--hidden`), dependency and app bundle folders like `node_modules` and `.app` (`--no-skip`), and folders with a [`CACHEDIR.TAG`](https://bford.info/cachedir/).

Remote folders need a Linux host (x86-64 or ARM64) and a pixe built with zig. See [#57](https://github.com/riadafridishibly/pixe/issues/57) for limits.

### Options

| Flag | |
|---|---|
| `--no-recursive` | Top level only |
| `--hidden` | Include dotfiles |
| `--no-skip` | Include `node_modules`, `.app`, etc. |
| `--min-size=SIZE` | Skip images smaller than `SIZE` (`20k`, `1m`) |
| `--ext=LIST` | Only list these file types (`jpg,png`; `raw` for every RAW format) |
| `--no-ext=LIST` | Leave out these file types |
| `-j N` | Scan threads (default: cores, max 16) |
| `--thumb-size=PTS` | Row height (default 200) |
| `--folders` | Folder headers |
| `--months` | Month headers, with a date sort |
| `--folder-view` | Start in folder view |
| `--sort=KEY` | `name` (default), `taken` or `modified`; dates sort newest first |
| `--full-path` | Show paths from the root |
| `--strip-gap=PTS` | Gap between images while swiping (default 20) |
| `--stats` | Print timings to stderr |
| `--no-cache` | Don't use the disk cache |
| `--cache-dir=PATH` | Default `~/Library/Caches/pixe` |
| `--cache-thumb-px=N` | Stored thumbnail size (default 400) |
| `--cache-quality=N` | Stored thumbnail JPEG quality, 50–95 (default 85) |
| `--cache-limit=GB` | Cache size limit (default 5) |
| `--clean-cache` | Delete the cache and exit |
| `--bench-thumbs DIR...` | Benchmark thumbnail decoding (`--size=N`, `--threads=N`) |

## Keys

### Grid

| Key | |
|---|---|
| Arrows, `h` `j` `k` `l` | Move |
| `n` `PgDn` / `p` `PgUp` | Page down / up |
| `g` `Home` / `G` `End` | First / last |
| `Enter`, click | Open |
| `+` `-` `0`, pinch | Thumbnail size |
| `Shift`+`F` | Folder headers |
| `b` | Folder view |
| `s` | Sort by name, date taken, date modified (in each folder with folder headers or view) |
| `Esc`, `Backspace`, `Cmd`+`↑` | Folder view: up a folder |
| `Cmd`+`Backspace` / `Cmd`+`Opt`+`Backspace` | Move to Trash / delete permanently |
| `f` | Fullscreen |
| `q` | Quit |

### Image

| Key | |
|---|---|
| `→` `l` `Space` / `←` `h` `Backspace` | Next / previous |
| Swipe, mouse wheel | Next / previous; pan when zoomed |
| Pinch, `Cmd`+scroll, double-click | Zoom |
| `+` `-` | Zoom in / out |
| `0` / `1` | Fit / actual size |
| `r` / `R` | Rotate right / left |
| `Tab` | RAW+JPEG: switch |
| `i` | Info drawer |
| `Cmd`+`C` / `Cmd`+`Opt`+`C` | Copy image / path |
| `Cmd`+`Backspace` / `Cmd`+`Opt`+`Backspace` | Move to Trash / delete permanently |
| `f` | Fullscreen |
| `Enter`, `Esc`, `q` | Back to grid |

### Command palette

| Key | |
|---|---|
| `Cmd`+`P` | Search photos and folders |
| `Cmd`+`Shift`+`P`, or `>` | Commands |
| `↑` `↓`, `Ctrl`+`P` / `Ctrl`+`N` | Choose |
| `Enter` | Open / run |
| `Esc` | Close |

## Development

```bash
./build.sh                  # release build -> build/pixe
./build.sh debug            # with SDL_GPU validation
./build.sh test
./build.sh run ~/Pictures   # build and run
./build.sh --parallel run   # faster build, less optimized
./build.sh -v               # verbose
tools/linux/run.sh ./build.sh test   # in a Linux container
```

Built on SDL3 and SDL_GPU (Metal, Vulkan), libjpeg-turbo, libpng, libwebp, lcms2, ImageIO, [flashraw](https://github.com/ybouane/flashraw) for RAW, SQLite and [Clay](https://github.com/nicbarker/clay). GIF decoding is our own. Design notes and benchmarks: [#27](https://github.com/riadafridishibly/pixe/issues/27).

v2 is a rewrite in Odin. The original Swift/Metal version is on [`main`](https://github.com/riadafridishibly/pixe/tree/main).

## License

MIT. Bundled: [Allo](https://github.com/joshpuckett/allo) font (OFL), [Lucide](https://lucide.dev) icons (ISC), Clay (zlib).
