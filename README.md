<p align="center"><img src="docs/hero.png" alt="Lenticular — handheld super-resolution" width="100%"></p>

<p align="center">
  <b>Shoot a burst by hand. Get one image with more detail than your sensor has.</b><br>
  Lenticular merges 8–20 handheld RAW frames into a single super-resolution image, the way the high-resolution
  modes of newer cameras do, with your own hand tremor doing the sensor shifting.
</p>

<p align="center">
  <a href="https://github.com/au12/Lenticular/releases/latest"><b>Download Lenticular.pkg</b></a> ·
  macOS 14+ on Apple silicon ·
  <a href="#shooting-for-lenticular">How to shoot</a> ·
  <a href="#troubleshooting-and-diagnostics">Diagnostics</a>
</p>

<p align="center"><img src="docs/screenshots/how-it-works.gif" alt="A burst stacking: frames arrive, align, a blurry one is left out, and they merge" width="640"></p>

## What it does

| | |
|---|---|
| **Up to 2× linear resolution** | A 30 MP EOS R becomes a ~100 MP image, a 50 MP 5DS R up to ~200 MP, with real recovered detail rather than interpolation. The scale advisor measures how much your hand actually moved and tells you what the burst supports. |
| **Magically lines everything up** | Keypoint matching, a joint bundle adjustment over every frame, a dense sub-pixel refinement of each frame's homography, then local motion correction for parallax and lens distortion. It copes with shakes of dozens of pixels and a few degrees of rotation. |
| **Never ghosts** | Every pixel of every frame is checked against the reference (or the burst's consensus) before it counts. Passers-by, cars, leaves and water are kept from one frame or erased entirely. |
| **Leaves out what hurts** | Blurry frames, frames from a different moment and frames that won't line up are dropped automatically, each with a plain-language reason. Partly soft frames count less exactly where they are soft. |
| **Crops itself** | The result is trimmed to the area enough frames covered, so there are no ragged edges or half-merged borders. Keep the camera's aspect ratio or lock any other. |
| **Verifies its own work** | After merging, the result is projected back into every frame; tiles where a frame disagrees are re-merged without it. |
| **Files your editor wants** | Linear DNG (white balance stays editable), 16-bit TIFF in ProPhoto RGB or Display P3, 32-bit float TIFF, OpenEXR, JPEG and HEIF. Several at once. |
| **Fast** | The merge runs on the GPU (Metal), checked against the CPU reference implementation the first time it runs on your Mac. RAW decoding is FlashRaw (Rust). |

<p align="center">
  <img src="docs/screenshots/burst.png" alt="A burst ready to stack" width="49%">
  <img src="docs/screenshots/result.png" alt="Before and after with the 100% loupe" width="49%">
</p>
<p align="center">
  <img src="docs/screenshots/processing.png" alt="Stacking in progress" width="49%">
  <img src="docs/screenshots/welcome.png" alt="Welcome screen" width="49%">
</p>

## Install

1. Download **[Lenticular.pkg](https://github.com/au12/Lenticular/releases/latest)** and open it.
2. Click through the installer. It puts Lenticular in /Applications and the `lenticular` command in /usr/local/bin, then opens the app.

<p align="center"><img src="docs/screenshots/installer.png" alt="The installer" width="560"></p>

The package is not notarized yet: if macOS says it can't check it, right-click the .pkg and choose **Open**.

## Using it

1. Drop RAW files or a folder on the window. Lenticular splits them into bursts by camera and timing.
2. Check the frames: click one to leave it out, right-click to make it the reference.
3. Pick a resolution (Auto is a good default), a crop, and the formats to save.
4. Press **Stack** (⌘↩). Several bursts? **Stack All** queues them.
5. Compare: drag the divider between the single frame and the merge, click anywhere for a 100% loupe, and turn on the trust map to see where frames were rejected.

### Which format for which editor

| Editor | Use | Notes |
|---|---|---|
| Lightroom / Camera Raw | **DNG (linear)** | Opens like a RAW: white balance, exposure and profiles all work. |
| DxO PhotoLab | **DNG (linear)**, with **TIFF 16-bit** as a fallback | PhotoLab's support for third-party linear DNGs depends on the version and camera; the TIFF always opens. **DNG (mosaic)** re-samples the merge to a Bayer pattern so DxO can run its own demosaicing and DeepPRIME. It's experimental: try it on your setup. |
| Capture One, darktable, RawTherapee | DNG (linear) or TIFF 16-bit | |
| Photoshop, Affinity, Pixelmator | TIFF 16-bit ProPhoto | |
| Compositing / HDR | TIFF 32-bit float or OpenEXR | Linear light, nothing clipped. |

## Shooting for Lenticular

- **Burst of 8–20 frames** in high-speed continuous drive. More frames = cleaner detail; returns diminish past ~20.
- **Hand-held, on purpose.** The tiny random shifts between frames are the signal. A tripod defeats it (use your camera's IBIS-shift mode if it has one).
- **Fast enough shutter** to freeze your hands within each frame: 1/(2× focal length) or faster. Motion blur inside a frame can't be undone.
- **Stop down a little, not a lot.** Around f/4–f/8 on full frame. Past the diffraction limit there's no detail to recover; the advisor warns you.
- **Electronic shutter is fine** if the scene is static and your camera's readout is fast; mechanical or EFCS avoids rolling-shutter skew.
- **Static scenes work best**, but moving bits are handled: they come from one frame, or turn on *Erase moving things*.

## How it works

```
RAW burst ─► FlashRaw decode ─► sharpness scoring ─► keypoints + matching ─► joint homography solve
          ─► reference choice (largest crop × sharpness) ─► dense refinement + local flow (parallax)
          ─► per-pixel robustness (vs reference or consensus) ─► scale advice + auto-crop
          ─► anisotropic kernel-regression merge on the GPU ─► verify & repair ─► false-colour suppression
          ─► DNG / TIFF / EXR
```

The merge follows *Handheld Multi-Frame Super-Resolution* (Wronski et al., SIGGRAPH 2019) and its open reference implementation (Lafenetre, Facciolo & Eboli, IPOL 2023): every raw Bayer sample of every frame is splatted onto the output grid through an anisotropic Gaussian kernel shaped by the local image structure (sharp across edges, long along them, smooth in flat areas), weighted by how much that pixel of that frame can be trusted. No demosaicing happens before the merge, which is why the result can hold detail no single frame has.

Lenticular adds the parts a desktop tool needs to work on any burst you throw at it: global keypoint alignment with a bundle adjustment across all frames, a dense homography refinement that reaches a few hundredths of a pixel, noise- and alias-aware local flow, sharpness weighting per region, exposure matching, hot-pixel removal, auto-crop, a scale advisor, a verify-and-repair pass and false-colour suppression.

The engine (`LenticularCore`) is plain Swift with no Apple frameworks, tested on synthetic bursts with known ground truth (a resolution chart over a dusk landscape, with optional parallax, moving objects, blurry and foreign frames): a 14-frame burst reconstructs at 2× about 9 dB above upscaling the best single frame, and the finest bar groups that alias in every frame resolve cleanly.

## Command line

```bash
lenticular stack ~/Pictures/burst-0412 -f dng,tiff16 -s auto
lenticular stack IMG_*.CR3 --aspect 3:2 --remove-moving -o ~/Desktop/out
lenticular info ~/Pictures/burst-0412          # metadata and burst grouping
lenticular synthetic --frames 12 --moving      # self-test with ground truth (prints PSNR)
lenticular simulate IMG_0412.CR3 --frames 12   # one of your RAWs becomes the scene of a simulated
                                               # handheld burst; prints what the merge recovers
lenticular gpu                                 # Metal merge vs CPU: agreement and speed
```

## Troubleshooting and diagnostics

Lenticular has a **debug mode** (on by default during 1.0 testing; Settings › Debug turns it off). It records, on your Mac only:

- log lines grouped by where in the code they come from, with counts;
- every stage of every merge, each frame's fate and the reason, the advisor's numbers, timings with percentiles;
- memory, CPU, thermal state and disk space every few seconds;
- whether the previous session ended unexpectedly, and a backtrace for any crash.

**Help › Export Diagnostics…** (⌥⌘D) saves all of it, plus macOS's crash reports for Lenticular, into **one .zip**. Send that file with a sentence about what happened. **Copy Debug Summary** puts a one-page summary on the clipboard to paste into a message.

<p align="center"><img src="docs/screenshots/settings.png" alt="Settings › Debug" width="480"></p>

Debug mode is self-contained (`Sources/LenticularDebug`): removing that target and the two lines that reference `DebugSupport` takes it out completely.

## Building from source

Needs Xcode 16 (or its Command Line Tools) and Rust ([rustup.rs](https://rustup.rs)).

```bash
git clone https://github.com/au12/Lenticular && cd lenticular
./build.sh                 # builds FlashRaw, then build/Lenticular.app
scripts/make_pkg.sh        # dist/Lenticular.pkg
swift test                 # engine tests (also run on Linux)
```

| Target | What it is |
|---|---|
| `LenticularCore` | The whole engine: alignment, robustness, merge, crop, writers. Pure Swift, cross-platform. |
| `LenticularRaw` | RAW decoding through FlashRaw's C ABI (statically linked). |
| `LenticularKit` | macOS glue: Metal merge, ImageIO, thumbnails, the job runner. |
| `LenticularApp` | The SwiftUI app. |
| `LenticularDebug` | Debug mode and the diagnostics bundle (removable). |
| `LenticularCLI` | The `lenticular` command. |

CI (GitHub Actions, Apple silicon) runs the tests, builds the app and the installer, installs it like a user would, checks the Metal merge against the CPU, takes the screenshots above and publishes the package.

## Credits

- B. Wronski, I. Garcia-Dorado, M. Ernst, D. Kelly, M. Krainin, C.-K. Liang, M. Levoy, P. Milanfar. *Handheld Multi-Frame Super-Resolution.* ACM TOG 38(4), 2019.
- J. Lafenetre, G. Facciolo, T. Eboli. *Implementing Handheld Burst Super-Resolution.* IPOL 13, 2023.
- [FlashRaw](https://github.com/ybouane/flashraw) for RAW decoding (MIT / Apache-2.0).

MIT licensed.
