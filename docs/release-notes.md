**Lenticular 1.4** — clean skies and water, and moving water like a long exposure.

### What's new
- **Smooth moving water.** A new option in the merge settings (Mac and web UI; `--smooth-motion` on the command line): water, waves, spray and leaves that keep moving through the whole burst blend into the silky look of a slow shutter, like a waterfall shot at a second or two. People, cars and birds passing through are still left out, and everything that stands still keeps its full detail.
- **No more bands and blotches in skies and calm water.** Light that changes during a burst, an overcast sky drifting and the sky reflected in still water used to be rejected patch by patch, which left a patchwork of slightly different levels: invisible at first, then blotches and bands once the picture was edited. Smooth differences like these are now averaged, which is also cleaner.
- **Moving water without the option** is kept as the reference frame saw it, as a whole, instead of a mix of moments that looked painted.
- More against banding: sharpness weighting blends between regions instead of stepping in 256-pixel squares, rejected areas and the verify pass's repairs fade out instead of ending in hard squares, and previews and JPEGs are dithered so smooth gradients don't show 8-bit steps.
- **Mac app memory.** A new merge frees the previous merge's full-size pixels when it starts rather than when it ends, and finished merges no longer keep every frame's motion field. Memory grew by about 1.7 GB with each merge in a session (9.5 GB at the peak on a 16 GB Mac), which slowed later merges.

Lenticular is handheld multi-frame super-resolution for RAW bursts: a Mac app for Apple silicon, and a Docker image with a web UI for Linux servers.

**Docker / Unraid:** `ghcr.io/au12/lenticular:latest` (port 8090; map your RAW folder to `/photos`, an output folder to `/output` and `/config`). The Unraid template is at `https://raw.githubusercontent.com/au12/lenticular/main/unraid/lenticular.xml`; see the README for the NVIDIA set-up.

**Mac:**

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
