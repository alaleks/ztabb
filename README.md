<p align="center">
  <img src=".github/logo.gif" alt="ztabb" width="112" height="112">
</p>

<h1 align="center">ztabb</h1>

<p align="center">
  <b>A fast, lightweight terminal in one native Zig binary.</b><br>
  Ready out of the box · sleeps at ~0% CPU · ~30 MB on disk · no Electron.<br>
  macOS · Linux · Windows
</p>

<p align="center">
  <a href="https://github.com/alaleks/ztabb/releases/latest"><img src="https://img.shields.io/github/v/release/alaleks/ztabb?style=flat-square&label=release&color=6C99BB" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/platforms-macOS%20%7C%20Linux%20%7C%20Windows-505050?style=flat-square" alt="Platforms">
  <img src="https://img.shields.io/badge/built%20with-Zig-E5B567?style=flat-square" alt="Built with Zig">
  <a href="LICENSE"><img src="https://img.shields.io/badge/licence-MIT-7E8E50?style=flat-square" alt="MIT Licence"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#built-for-daily-work">Features</a> ·
  <a href="#performance--footprint">Performance</a> ·
  <a href="#keys">Keys</a> ·
  <a href="#configuration">Config</a> ·
  <a href="#build-from-source">Build</a>
</p>

<p align="center">
  <img src=".github/demo.gif" alt="ztabb demo: live syntax highlighting, split panes, scrollback search, SSH launcher, command palette, and live light/dark theme switching" width="840">
</p>

<p align="center">
  <sub>Rendered directly by ztabb's own engine (<code>zig build demo</code>) — live command highlighting, splits, search, SSH picker, command palette, and instant theme switching.</sub>
</p>

---

| **1 process** | **~0% idle CPU** | **~23 MB app RAM** | **63 KB / new tab** | **~30 MB on disk** |
| :---: | :---: | :---: | :---: | :---: |
| Single native binary, zero runtime bloat | Event-driven redraws — saves battery | Plus GPU/window context (110 MB total) | Open 20 tabs without noticing | No Electron, no external libraries |

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/alaleks/ztabb/master/install.sh | sh
```

The installer picks the right build, verifies its SHA-256 checksum, and installs to `/Applications` (macOS) or `/usr/local` (Linux). Pin a version with `ZTABB_VERSION` or change the destination with `ZTABB_PREFIX`.

<details>
<summary>Manual download (macOS / Linux / Windows)</summary>

Grab a build from the [latest release](https://github.com/alaleks/ztabb/releases/latest) (`checksums.txt` holds the SHA-256 of each):

| File                        | Platform                    |
| --------------------------- | --------------------------- |
| `ztabb-aarch64-macos.zip`   | macOS, Apple Silicon (.app) |
| `ztabb-x86_64-macos.zip`    | macOS, Intel (.app)         |
| `ztabb-x86_64-linux.tar.gz` | Linux x86_64                |
| `ztabb-x86_64-windows.zip`  | Windows x86_64              |

- **macOS:** move `ztabb.app` to `/Applications`. The app is ad-hoc signed, so on first launch right-click → **Open**, or run:
  ```sh
  xattr -dr com.apple.quarantine /Applications/ztabb.app
  ```
- **Linux:** self-contained binary — SDL3 is linked in, no extra packages needed.
- **Windows:** unpack the zip and run `ztabb.exe` (self-contained).

</details>

## Built for daily work

Most terminals force a trade-off: Electron apps feel friendly out of the box but burn 400+ MB of RAM and spin up 5 processes; minimal native terminals are fast but ask you to wire up fonts, themes, tmux, and an SSH manager yourself. **ztabb** gives you the practical everyday tools in one tiny native executable.

- **Looks sharp on first launch** — JetBrains Mono with programming ligatures, pixel-snapped procedural box-drawing, Powerline glyphs, and WCAG-checked dark & light themes are built in. Press `Cmd+Y` to toggle themes live — text already on screen recolours instantly.
- **Tabs & splits without tmux** — split in any direction (`Cmd+D` / `Cmd+E`), drag split dividers with the mouse (double-click to reset 50/50) or resize with `Cmd+Alt+←→↑↓`, zoom any pane to full tab (`Cmd+Enter`), inherit the current working directory (`OSC 7`), dim unfocused panes with a hollow cursor, spot background tab activity via subtle badges, and jump straight between prompts (`OSC 133`).
- **SSH in one keystroke (`Cmd+S`)** — reads `~/.ssh/config` directly and reuses connections via `ControlMaster` multiplexing. When a network drops, ztabb keeps the tab and its scrollback; hit `Enter` to reconnect.
- **Catch mistakes before hitting Enter** — live syntax highlighting colours commands, flags, strings, paths, and operators as you type (`Cmd+L`), while a multiline paste guard asks for confirmation before an accidental paste runs destructive commands.
- **Instant search & Command Palette** — press `Cmd+F` for zero-allocation incremental search across scrollback, or `Cmd+P` to trigger any action without memorizing shortcuts.
- **Ready for modern TUIs & CLI agents** — flicker-free synchronized output (`?2026`), Kitty Keyboard Protocol (`CSI u`), `Shift+drag` text selection even while Vim or an AI coding agent owns the mouse, and `Shift+click` to open `OSC 8` hyperlinks and plain URLs.

<details>
<summary>Full VT / xterm compatibility</summary>

- Alternate screen, scroll regions, 256 colours and 24-bit truecolor
- Re-wraps lines on resize — including scrollback history
- `DECSCUSR` cursor shapes, styled underlines (`SGR 4:x`, `SGR 58`)
- Synchronized output (`DECSET ?2026`)
- Bracketed paste with multiline guard outside bracketed-paste mode
- Mouse reporting, `OSC 52` clipboard copy, `OSC 8` hyperlinks, `OSC 7` cwd, `OSC 133` prompt marks
- Kitty Keyboard Protocol (`CSI u`)
- Native CoreText color emoji & CJK fallback on macOS

</details>

## Performance & footprint

Measured on Apple Silicon running alongside [Tabby](https://tabby.sh):

|               | **ztabb**  | Tabby  | Difference       |
| ------------- | ---------- | ------ | ---------------- |
| **Memory**    | **110 MB** | 459 MB | **4.2× less**    |
| **Processes** | **1**      | 5      | **Single binary**|
| **On disk**   | **≈30 MB** | 379 MB | **12× smaller**  |

> *Honest note:* this is a real-world side-by-side reading, not a synthetic benchmark. Of ztabb's 110 MB RSS on macOS, ~88 MB is the OS window and Metal graphics context itself; ztabb's own memory share is about **23 MB**.

### Why it stays fast and quiet

| Under the hood | What it means for you |
| --- | --- |
| **Event-driven rendering** — redraws only when output or input changes | **~0% idle CPU** — no 60 fps loop burning battery on a motionless prompt |
| **16 bytes/cell · 63 KB per tab · 4 MB scrollback cap per tab** | Open **20+ tabs** and still use less RAM than a single empty Electron window |
| **Zero allocations in hot paths** (render loop, parser, scrollback search) | No GC pauses or stutter during heavy builds, test runs, or `Cmd+F` searches |
| **SIMD ASCII fast path + 3-pass GPU batching + O(1) clock/LRU glyph cache** | Smooth scrolling and instant response even when dumping huge logs |

## Keys

Don't want to memorize shortcuts? Press **`Cmd+P`** to open the Command Palette.

The modifier is **Cmd** or **Ctrl+Shift** — both work everywhere. Plain **Ctrl** stays with the shell.

| Key                         | Action                                     |
| --------------------------- | ------------------------------------------ |
| `Cmd+P`                     | Command palette                            |
| `Cmd+F`                     | Find in scrollback (`Enter` / `Shift+Enter`) |
| `Cmd+T` / `Cmd+N`           | New tab (inherits current directory)       |
| `Cmd+D` / `Cmd+E`           | Split right / down (inherits directory)    |
| `Cmd+←→↑↓`                  | Move between panes (or prompts if 1 pane)  |
| `Cmd+Alt+←→↑↓`              | Resize active split pane                   |
| `Cmd+Enter`                 | Zoom / unzoom active pane                  |
| `Cmd+W`                     | Close pane                                 |
| `Cmd+1…9`, `Cmd+[` `]`      | Switch tab                                 |
| `Cmd+S`                     | SSH connections (`~/.ssh/config`)          |
| `Cmd+Y`                     | Toggle light / dark theme                  |
| `Cmd+L`                     | Toggle command highlighting                |
| `Cmd+=` `-` `0`             | Font size up / down / reset                |
| `Cmd+PageUp` / `PageDown`   | Jump to previous / next prompt (`OSC 133`) |
| `Shift+PageUp` / `PageDown` | Scroll history                             |
| `Cmd+C` / `Cmd+V`           | Copy / paste                               |

**Mouse & tips:**
- **Drag a split divider** to resize panes; **double-click** a divider to reset 50/50.
- **Scroll** over any pane — unfocused panes scroll under the pointer without stealing focus.
- **Ctrl+C** copies when there is a selection, sends `SIGINT` otherwise.
- **Double-click** selects a word, **triple-click** selects the whole wrapped line, **Alt+drag** draws a rectangular block selection.
- **Shift+drag** selects text while a program (Vim, an agent) owns the mouse; **Shift+click** opens links.
- **Right-click** a pane for copy/paste/split/zoom/equalize/close, or a tab to close it, all tabs, or tabs to its left/right.
- Start in light mode directly with `ZTABB_THEME=light ztabb`.

## Configuration

No config file is required. If you create `~/.config/ztabb/config` (or `$XDG_CONFIG_HOME/ztabb/config`), ztabb **reloads it live** without restarting:

```ini
theme = dark          # dark | light
font_size = 14        # snapped to the nearest baked point size
highlight = true      # live command-line syntax highlighting
cursor_style = block  # block | underline | bar
cursor_blink = false  # true | false
paste_guard = true    # confirm multiline paste outside bracketed paste
remember_window = true # restore last window size, position and maximized state
window_width = 1200   # initial width in points (used when no saved state)
window_height = 720   # initial height in points (used when no saved state)

# Optional custom theme colours (hex #RRGGBB; tab chrome auto-derives from bg/fg)
bg = #1e1e2e
fg = #cdd6f4
cursor_color = #f5e0dc
selection = #45475a
ansi.1 = #f38ba8
ansi.4 = #89b4fa

# Optional key bindings (uses Cmd or Ctrl+Shift; `none` unbinds a default)
bind.clear_scrollback = k
bind.split_right = d
bind.command_palette = p
```

## Build from source

Requires **Zig 0.17.0** and SDL3 (`brew install sdl3` on macOS; `sh tools/install-sdl3-linux.sh` on Linux):

```sh
zig build run
zig build test
```

<details>
<summary>Self-contained static builds (macOS / Linux / Windows)</summary>

Build an executable with SDL3 statically linked (requires Git, CMake, and Ninja; no system SDL3 install needed).

On Debian / Ubuntu, install the X11 and Wayland development packages first:

```sh
sudo apt-get install -y libx11-dev libxext-dev libxrandr-dev \
  libxcursor-dev libxfixes-dev libxi-dev libxss-dev libxtst-dev \
  libwayland-dev wayland-protocols libxkbcommon-dev libegl1-mesa-dev
```

Then build SDL3 and ztabb:

```sh
sh tools/build-static-sdl3.sh
zig build -Doptimize=ReleaseFast -Dsdl3-static=zig-out/sdl3-static/lib/libSDL3.a
```

- **macOS `.app` bundle:**
  ```sh
  zig build bundle -Doptimize=ReleaseFast -Dsdl3-static=zig-out/sdl3-static/lib/libSDL3.a
  ```
- **Windows:** run `vcpkg install sdl3:x64-windows-static`, then:
  ```sh
  zig build -Dtarget=x86_64-windows-msvc -Dsdl3-static=<vcpkg>/installed/x64-windows-static/lib/SDL3-static.lib
  ```

</details>

<details>
<summary>Artwork, demo GIF, and font baking</summary>

```sh
zig build icon     # zig-out/ztabb.icns
zig build logo     # .github/logo.gif (needs ffmpeg)
zig build demo     # .github/demo.gif (needs ffmpeg)
```

Re-baking the embedded font is only needed to change the character set (requires macOS with JetBrains Mono installed):

```sh
cc -O2 -o /tmp/genfont tools/genfont.c -lm \
   -framework CoreText -framework CoreGraphics -framework CoreFoundation
/tmp/genfont       # writes src/font.dat and src/font_data.zig
```

</details>

## Licence

MIT — see [LICENSE](LICENSE) — except `src/font.dat`, `src/font_data.zig`, and the glyph data compiled from them, which are derived from JetBrains Mono and are **OFL 1.1**. Release binaries also include SDL3 under its own licence. See [NOTICE](NOTICE), [licenses/JetBrainsMono-OFL.txt](licenses/JetBrainsMono-OFL.txt), and [licenses/SDL3.txt](licenses/SDL3.txt).
