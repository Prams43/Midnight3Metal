<p align="center">
  <img src="ios-app/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png" width="180" alt="Midnight3Metal Logo" />
</p>

<h1 align="center">Midnight3Metal</h1>

<p align="center">
  <strong>Native iOS (ARM64 / Metal) Static Recompilation Port of Midnight Club 3: DUB Edition Remix</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Apple_iOS-arm64-007AFF?style=flat&logo=apple&logoColor=white" alt="Apple iOS arm64" />
  <img src="https://img.shields.io/badge/renderer-Metal-6E54F0?style=flat" alt="Renderer Metal" />
  <img src="https://img.shields.io/badge/x86-static_recompilation-F59E0B?style=flat" alt="x86 Static Recompilation" />
  <img src="https://img.shields.io/badge/iOS_target-13.0%2B-007AFF?style=flat" alt="iOS Target 13.0+" />
  <img src="https://img.shields.io/badge/no_JIT-required-22C55E?style=flat" alt="No JIT Required" />
  <img src="https://img.shields.io/badge/direct_ISO%2FXISO-supported-10B981?style=flat" alt="Direct ISO/XISO Supported" />
  <br />
  <img src="https://img.shields.io/badge/platform-iPhone_%2F_iPad-007AFF?style=flat" alt="Platform iPhone / iPad" />
  <img src="https://img.shields.io/badge/Xbox_XDK-5849-107C10?style=flat" alt="Xbox XDK 5849" />
  <img src="https://img.shields.io/badge/audio-DirectSound_%2F_AudioQueue-14B8A6?style=flat" alt="Audio DirectSound / AudioQueue" />
  <img src="https://img.shields.io/badge/input-Liquid_Glass_Touch_HUD-22C55E?style=flat" alt="Input Liquid Glass Touch HUD" />
  <img src="https://img.shields.io/badge/license-GPL--3.0-blue?style=flat" alt="License GPL-3.0" />
  <img src="https://img.shields.io/badge/game_data-not_included-E11D48?style=flat" alt="Game Data Not Included" />
</p>

**Midnight3Metal** is a native **iOS (ARM64 / Apple Metal)** static recompilation port of the original Xbox **Midnight Club 3: DUB Edition Remix**, developed by **Prams43**.

Instead of running an x86 CPU emulator or requiring JIT, the original Xbox executable (`default.xbe`) is statically recompiled ahead of time into portable C++ and linked against a native iOS runtime powered by **Apple Metal**, **Audio Queue Services**, and **UIKit** Liquid Glass touch controls — delivering smooth **50–60 FPS** gameplay natively on iPhone and iPad with **no jailbreak and no JIT**.

> **Disclaimer:** This repository contains **source code, runtime libraries, and build configuration only**. No copyrighted game binaries (`default.xbe`), assets, textures, audio, or Xbox SDK files are included. You must supply your own legally obtained original Xbox copy of *Midnight Club 3: DUB Edition Remix*.

---

## Screenshots

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/launcher.jpg" alt="Pre-Launch Setup & File Check" />
      <br />
      <sub><strong>Pre-Launch Setup &amp; File Verification</strong> — Live asset check &amp; graphics/HUD settings</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/title_screen.jpg" alt="Title Screen" />
      <br />
      <sub><strong>Title Screen (60 FPS)</strong> — Native 3D frontend &amp; Liquid Glass menu controls</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/gameplay_tokyo.jpg" alt="Tokyo Open-World Gameplay" />
      <br />
      <sub><strong>Tokyo Open-World Driving (60 FPS)</strong> — CLK GTR with Liquid Glass HUD &amp; custom minimap</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/hud_editor.jpg" alt="In-Game HUD & Minimap Editor" />
      <br />
      <sub><strong>In-Game HUD &amp; Minimap Editor (⚙)</strong> — Drag, resize &amp; adjust opacity live in-game</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/garage_skyline.jpg" alt="Garage - Nissan Skyline" />
      <br />
      <sub><strong>Garage Customization</strong> — Full 3D vehicle viewer ('02 Skyline) &amp; auto Menu HUD</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/garage_clkgtr.jpg" alt="Garage - CLK GTR" />
      <br />
      <sub><strong>Manage Vehicles (58 FPS)</strong> — Class A Exotics (CLK GTR) in 128 MB guest RAM mode</sub>
    </td>
  </tr>
</table>

---

## Current Status & Compatibility

| Subsystem | Status | Notes |
| :--- | :---: | :--- |
| **Native ARM64 Execution (No JIT)** | ✅ Working | Ahead-of-time static recompilation; runs on stock iOS 13.0+ devices |
| **Direct Xbox `.iso` / `.xiso` Loading** | ✅ Working | Supports full Redump ISOs & XISOs directly — **no PC or extraction needed** (extracted files also supported) |
| **Open-World Cities & Career / Tokyo Challenge** | ✅ Working | San Diego, Atlanta, Detroit, and Tokyo fully playable at up to **60 FPS** |
| **Metal 3D Rendering & Shaders** | ✅ Working | NV2A fixed-function, vertex shaders, pixel combiners, real-time headlight beams, `Depth32Float_Stencil8`, two-pass signed blend, P8 palettes, cube maps, depth-bias anti-Z-fighting |
| **Garage & Car Customization** | ✅ Working | 128 MB guest memory mode expands the game heap (47 MB → 111 MB) to prevent Garage OOM crashes |
| **Audio (Music + 3D Vehicle SFX)** | ✅ Working | 48 kHz DirectSound/XACT mixer on Audio Queue Services; uninterrupted soundtrack playback, LFE/I3DL2 collision folddown & 3D engine/NOS/crash SFX |
| **Bink FMV Cutscenes** | ✅ Working | Intro & career Bink movies decoded and rendered natively |
| **Touch Controls & HUD/Minimap Editor** | ✅ Working | iOS Liquid Glass icons, Steer Arrows / Analog Stick, in-game Right Analog Stick (`R`), Garage 360° touch-drag camera, draggable & resizable buttons and in-game minimap |
| **Save Data & Profiles** | ✅ Working | Persisted in `MC3 Remix/save/E/UDATA/54540079/` |
| **Xbox Live / Online Multiplayer** | ⛔ Offline | Stubbed cleanly so single-player career, arcade, and garage work without errors |

### Known Notes
- **First-time shader compilation:** The first time a new city, vehicle shader, or visual effect appears in a session, Apple Metal compiles its MSL pipeline state on demand, which can cause brief one-time micro-stutters before smoothing out to 50–60 FPS.
- **iOS Files folder & updating builds:** Open `MC3 Remix` at least once after installation so iOS creates and exposes `On My iPhone → MC3 Remix`. When updating to a newer IPA, install over the existing app (using the same bundle ID) to keep your `save/` folder and `.iso` intact.
- **Imported Xbox saves:** Retail Xbox saves downloaded from the internet must be re-signed for the runtime's zeroed `XboxSignatureKey` (`HMAC-SHA1` over the trailing 20 bytes of `.mc3Remix` files) to avoid a *"damaged game"* message.
- **HUD layout reset & diagnostics:** If any customized HUD button (including the Right Analog Stick `R` or minimap) gets moved off-screen, open the **HUD Editor (`⚙`)** and tap **`RESET`** to restore defaults. When capturing iOS console logs for troubleshooting, filter by the `metal:` prefix for renderer diagnostics.

---

## Key Features

- **Native Apple Metal Renderer (`sdk/runtime/gpu/metal.mm`)**
  - Translates NV2A fixed-function pipelines, programmable vertex shaders, and Xbox pixel combiners directly to Metal Shading Language (MSL).
  - Supports offscreen render targets keyed by `(va, width, height)`, feedback copies, `DepthCopy` downscaling (`640×480` → `320×240`), hardware `depth2d` shadow comparison sampling, viewport/scissor clipping, masked/sub-rect clears, hardware stencil (`Depth32Float_Stencil8`), two-pass signed blend (`ADD_SIGNED` / `REVSUBTRACT_SIGNED`), real-time depth-projected car headlight beams, NV2A polygon offset / depth-bias (eliminating road Z-fighting), backface culling, P8 paletted textures, cube/3D textures, and Bink video decoding.
  - Triple-buffered transient upload ring buffer (`MTLBuffer`), zero-copy vertex layouts, and per-encoder state caching for high frame rates without sacrificing visual quality.
  - Preserves live offscreen GPU render targets (such as neon masks and reflection maps) via memory-signature validation across unchanged `BlockOnResource` / `Lock` syncs, with guest-space half-texel alignment for post-processing passes.
  - Configurable **Resolution Scale** (`1.0x 480p` / `1.5x 720p` / `2.0x 960p`), **Anisotropic 8x Filtering**, **Frame Rate Cap** (`60` / `30 FPS`), and **Balanced Peripheral Motion Blur**.
- **Xbox DirectSound & XACT Software Mixer (`sdk/runtime/xdk/dsound.cpp`)**
  - Full HLE DirectSound buffer and stream mixer on Apple Audio Queue Services (`48 kHz` stereo float, `20 ms × 4` queued buffers) with Xbox ADPCM/PCM decoding, 3D surround + LFE/I3DL2 stereo downmix for full-impact collisions, submix pitch bending (engine RPM), envelopes, underrun-safe music streaming with `EINTR`/partial-read retry handling on `.iso`/`.xiso` and APFS reads, and clean async `FlushEx` stream lifecycles.
- **Pre-Launch Setup, Direct ISO Support & File Integrity Screen (`ios-app/ViewController.mm`)**
  - Supports loading **direct Xbox `.iso` / `.xiso` disc images** (both full Redump ISOs and XISOs — **no PC or extraction required**) as well as extracted `default.xbe` folders.
  - Automatically creates `MC3 Remix/save/` and a helper note on first launch so **`Files → On My iPhone → MC3 Remix`** appears immediately in the iOS Files app.
  - Built-in **`IMPORT ISO`** picker validates the Xbox disc header before importing, verifies `default.xbe` (`GAME ISO DETECTED`), and keeps save data completely separate in `save/E/UDATA/54540079/`.
  - Lets you configure resolution, filtering, FPS cap, motion blur, minimap position, steering mode, FPS overlay, and audio before entering the game.
- **iOS Liquid Glass Touch HUD & Live Minimap Editor (`sdk/runtime/app/ios_touch_controls.mm`)**
  - Custom translucent **iOS Liquid Glass** button icon set (gas/brake pedals, left analog stick / steer arrows, in-game right analog stick `R`, handbrake, nitro, special ability, camera, look back, headlights, next track, pause, map, and menu controls).
  - Auto-switches between **Driving** and **Menu / Garage** control layouts (with manual override), including single-finger touch-drag anywhere on screen to smoothly orbit the Garage camera 360° alongside `ZOOM-`/`ZOOM+` and `VIEW`.
  - Tap **`⚙`** in-game to open the frosted-glass **HUD Editor** — drag any touch button **or the in-game Xbox minimap** anywhere on screen, resize individual buttons or scale the entire HUD, adjust opacity, toggle minimap/FPS visibility, and save your layout across sessions.
- **Automated CI iOS IPA Build (`.github/workflows/ios-build.yml`)**
  - Compiles an unsigned ARM64 Release `.ipa` on `macos-15` via Xcode with **`ccache`** and cached `xbe_recomp` builds for fast incremental CI runs.

---

## Requirements & Installation on iOS

No jailbreak and **no JIT** are required.

### Requirements
- **Device:** iPhone or iPad with ARM64 Apple Silicon (iOS / iPadOS **13.0+**, 60 FPS recommended on A12 / iPhone XS or newer).
- **Game Copy:** Your own legally obtained original Xbox copy of **Midnight Club 3: DUB Edition Remix** — either a single **`.iso` / `.xiso` disc image** *(recommended — no PC or extraction required!)* or an extracted `default.xbe` + game folders (~4.5 GB).
- **Sideloading Tool:** AltStore, SideStore, Sideloadly, TrollStore, Feather, or Xcode.

### Step-by-Step Setup (No PC Required!)
1. **Download the `.ipa`** from the [Releases](https://github.com/Prams43/Midnight3Metal/releases/latest) page (or build it yourself with Xcode / `.github/workflows/ios-build.yml`).
2. **Sign & install** the `.ipa` onto your iPhone or iPad using your preferred sideloading tool, then **open `MC3 Remix` once** so iOS exposes its folder in the **Files** app.
3. **Add your Xbox `.iso` / `.xiso` (no extraction needed!) or extracted files:**
   - **Option A — Move `.iso` / `.xiso` in iOS Files *(Recommended — fastest, no extra storage used)*:**
     - Open the iOS **Files** app → locate your Xbox `.iso` or `.xiso` (e.g. in *Downloads*) → long-press → **Move** → **On My iPhone → `MC3 Remix`** → **Move**.
   - **Option B — Built-in `IMPORT ISO` Button *(Direct from launcher)*:**
     - Open `MC3 Remix`, tap **`IMPORT ISO`**, and select your Xbox `.iso` or `.xiso` from *Downloads* or *iCloud Drive*.
   - **Option C — Extracted Xbox Files *(Legacy / PC users)*:**
     - Copy **`default.xbe`** and all extracted Xbox game folders directly into **Files → On My iPhone → `MC3 Remix/`**.
   ```text
   On My iPhone/MC3 Remix/
   ├── MidnightClub3Remix.iso    (Option A/B: single Xbox ISO/XISO — no extraction needed!)
   │   — OR —
   ├── default.xbe + assets_x.dat (Option C: extracted Xbox files)
   └── save/                     (created automatically on first launch; safe across updates)
       └── E/UDATA/54540079/     (your Xbox profile & career saves)
   ```
4. **Launch `MC3 Remix`** in landscape orientation:
   - Confirm the launcher shows **`● GAME ISO DETECTED`** (or **`● GAME FILES DETECTED`**) in green.
   - Choose your preferred Resolution Scale (`1.0x` / `1.5x` / `2.0x`), Texture Filtering, Frame Rate Limit, Motion Blur, and Steering style, then tap **`PLAY GAME`**.

---

## Controls

- **Touch Controls (Liquid Glass HUD):**
  - Automatically switches between **Driving** (gas, brake/reverse, handbrake, nitro, special/zone, steer arrows or left analog stick, right analog stick `R` for camera look & weight transfer/hydraulics, pause, map, camera, look back, headlights, next track) and **Menu / Garage** (D-pad, accept, back, `VIEW`, `ZOOM-`/`ZOOM+`).
  - **Garage 360° Camera:** Touch and drag anywhere on the open screen in the Garage to rotate and tilt around your vehicle smoothly.
  - Tap **`⚙`** in the top bar at any time to drag/resize buttons and reposition the in-game minimap.

---

## Repository Structure

```text
.
├── config/                 # Recompiler configuration & Xbox XDK 5849 symbol maps (game.toml)
├── docs/screenshots/       # Showcase screenshots for README
├── ios-app/                # iOS UIKit + CAMetalLayer host app, Info.plist, Liquid Glass icons
├── ios-game-runtime/       # Lightweight iOS SDK compile-check target for core runtime modules
├── sdk/
│   ├── runtime/
│   │   ├── app/            # iOS Liquid Glass touch HUD & minimap editor (ios_touch_controls.mm)
│   │   ├── audio/          # Apple AudioQueue backend (audio_apple.mm) & XAudio2 backend
│   │   ├── core/           # Input abstraction, logging, hitch profiler
│   │   ├── cpu/            # x86 execution context & static dispatch tables
│   │   ├── gpu/            # NV2A/D3D8 state, vertex assembler, HLSL->MSL translator, Metal backend
│   │   ├── kernel/         # Xbox kernel HLE (threads, timers, DPC/APC, 128 MB VM, VFS)
│   │   └── xdk/            # DirectSound/XACT, XAPI/XInput, XNet/XOnline HLE modules
│   └── xdk/                # XDK 5849 struct layouts and signature definitions
├── src/                    # Game-specific hooks, patches, and career/traffic bridges
├── tools/                  # Repository cleanliness guard & helper scripts
└── .github/workflows/      # GitHub Actions CI workflow for iOS IPA builds
```

---

## Development & Repo Hygiene

Before committing changes, run the repository cleanliness check to verify that no game assets, build outputs, or temporary files are tracked:

```bash
python tools/check_repo_clean.py
```

---

## Credits, License & Legal

- **iOS Metal Port, Liquid Glass HUD & Launcher:** [Prams43](https://github.com/Prams43)
- **Upstream Static Recompilation Runtime & Xbox XDK SDK:** Built upon the open-source Xbox XBE Recomp / `mc3port` ecosystem (see [NOTICE.md](NOTICE.md) and [sdk/THIRD_PARTY.txt](sdk/THIRD_PARTY.txt)).
- **License:**
  - The iOS port and project code in this repository are licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE).
  - The modified Xbox XBE Recomp SDK under `sdk/` retains its original **MIT License** — see [sdk/LICENSE](sdk/LICENSE) and [NOTICE.md](NOTICE.md).
- **Legal:** This project is intended for preservation, research, and educational purposes. *Midnight Club 3: DUB Edition Remix* is a trademark of Rockstar Games / Take-Two Interactive. Original Xbox and DirectSound/XACT are trademarks of Microsoft Corporation.
