**Lenticular 1.2** — cleaner detail: no ladders, fringes or halos.

### What's new
- **Thin lines stay clean.** The colour clean-up after the merge used a plain median of the colour differences, which let a thin line take the colour of whatever surrounded it, in spots along its length: a pale spine over green came out with ladders and green speckles, and sharpening made them worse. It now only consults neighbours of similar brightness and keeps luminance exactly as merged. This was most of the "crunchy" look on spines, hairs, twigs and grass.
- **Lens colour fringes corrected.** Lateral chromatic aberration (red and blue imaged a little larger or smaller than green, growing towards the corners) is measured on the burst and corrected while the raw samples are gathered, before anything is interpolated, so it is removed rather than smeared. On the test lens that was up to 1 px of red and 1.7 px of blue at the corners. The quality notes say how much was corrected.
- **Sharpening without halos.** Natural and Crisp now hold the result within a hair of the local range of the original (less below than above, since dark rims are what the eye catches), give strong edges less and fine texture the full amount, damp ringing with a total-variation term, and ease off where the merge had few frames to work with. On simulated bursts both settings now land closer to the true scene than 1.1's (Natural +0.7 dB at 2×, +1.7 dB at 1.5×).
- **Smoother where few frames agree.** Where most of the burst is rejected (motion, parallax), the reference frame's kernel now widens gradually as trust drops instead of in one step, which takes out the colour speckles and jagged edges such spots used to get.
- Kernel shape and trust are read smoothly between grid cells instead of in 2-pixel steps.

Lenticular is handheld multi-frame super-resolution for RAW bursts, on Apple silicon.

Install or update from Terminal, with no Gatekeeper prompt:

```bash
curl -fsSL https://raw.githubusercontent.com/au12/Lenticular/main/get.sh | bash
```

Or download **Lenticular.pkg** below (it isn't notarized: if macOS won't open it, use System Settings → Privacy & Security → Open Anyway). It installs the app in /Applications and the `lenticular` command in /usr/local/bin, then opens Lenticular. To remove everything: `curl -fsSL https://raw.githubusercontent.com/au12/Lenticular/main/uninstall.sh | bash`.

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
Debug mode is on during testing. **Help › Export Diagnostics…** (⌥⌘D) saves the logs, telemetry and any crash reports in one .zip to send along with a sentence about what happened.

### Command line
`lenticular stack`, `info`, `simulate` (scores the merge on a simulated burst made from one of your RAWs), `synthetic` and `gpu`. Run `lenticular` for the details.
