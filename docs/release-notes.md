**Lenticular 1.1** — sharper merges, smarter bursts.

### What's new
- **Per-pixel alignment.** After the tile flow, a patch-wise inverse search lines up every textured patch to within a few hundredths of a pixel, with guards against aliases, flat areas and things that move on their own. On a real handheld burst with parallax and a large shake it cut the misalignment on the subject 3–6×, so all ten frames counted instead of four.
- **Moving vignetting evened out.** RAW files keep the lens's dark corners; when your hand moves the camera they move too, and the same spot can be 10–20% darker in one frame than another. Each frame now gets a smooth brightness correction, so good pixels are no longer rejected as "motion".
- **Capture sharpening** (Off / Natural / Crisp, Natural by default): a Richardson-Lucy deconvolution calibrated on simulated bursts undoes the softness the merge itself adds. The merge has the signal-to-noise for it; flat areas stay smooth.
- **Actual-pixel comparison.** 100% and 200% buttons put the single frame and the merge side by side at full resolution; drag to move around. The single frame gets the same sharpening, so the comparison is like for like.
- **Bursts that stay together.** Files are grouped by camera, lens, settings and scene (a thumbnail fingerprint), so a pause to re-brace no longer splits a series. Select several bursts and **Merge** them (⇧⌘M), or right-click a frame to **Split** a burst there.
- `lenticular info` explains why each burst ends; diagnostics record the grouping decisions, per-frame brightness corrections and sharpening.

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
