**Lenticular 1.0** — handheld multi-frame super-resolution for RAW bursts, on Apple silicon.

Download **Lenticular.pkg** below and open it. It installs the app in /Applications and the `lenticular` command in /usr/local/bin, then opens Lenticular. (The package isn't notarized yet: if macOS won't open it, right-click it and choose Open.)

### What it does
- Drop 8–20 handheld RAW frames (Canon CR3 and CR2, and most other formats through FlashRaw); get one image with up to twice the linear resolution
- Sub-pixel alignment: keypoints, a joint solve across every frame, a dense refinement of each frame's homography, then local motion correction for parallax
- Per-pixel trust: passers-by, cars and leaves never ghost; **Erase moving things** takes them out entirely
- Blurry frames, frames from another moment and frames that won't line up are left out, each with a reason
- Automatic crop to the area enough frames covered, with an aspect-ratio lock
- Verify and repair: the result is checked against every frame and disagreeing tiles are re-merged
- False-colour suppression: no moiré colour in fine repeating detail
- Merges on the GPU (Metal), verified against the CPU the first time it runs; falls back to the CPU on any GPU error
- Saves DNG (linear, or mosaic for DxO trials), 16-bit TIFF in ProPhoto RGB or Display P3, 32-bit float TIFF, OpenEXR, JPEG and HEIF

### When something goes wrong
Debug mode is on during 1.0 testing. **Help › Export Diagnostics…** (⌥⌘D) saves the logs, telemetry and any crash reports in one .zip to send along with a sentence about what happened.

### Command line
`lenticular stack`, `info`, `simulate` (scores the merge on a simulated burst made from one of your RAWs), `synthetic` and `gpu`. Run `lenticular` for the details.
