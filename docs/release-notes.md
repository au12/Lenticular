**Lenticular 1.3** — on your server too: a web UI, Docker and Unraid, and NVIDIA GPUs.

### What's new
- **Self-hosted, with a web UI.** The same engine runs in a Docker container (`ghcr.io/au12/lenticular`) with a web UI for desktop and phone: browse your RAW library, open a burst, leave out frames or pick the reference, split or join bursts, merge, and compare the result with the reference frame at 100% in a zoomable viewer (with the trust overlay). Merges queue up and run one at a time, each in its own process, so a crash or a memory spike never takes the server down.
- **NVIDIA GPUs.** The merge runs on NVIDIA GPUs through CUDA: the kernel is compiled when needed for whatever card is there (Maxwell to Blackwell) and checked against the CPU merge before it's trusted, and any GPU problem finishes the merge on the CPU. Frames go to the GPU in bands holding only the rows each part of the image needs, so a 4 GB card merges bursts bigger than its memory.
- **Unraid template**, with the NVIDIA runtime set-up explained. Files are written as PUID:PGID with your UMASK, and the photo library can stay read-only.
- **Send to Lenticular from Hyperfocal.** Selected frames or a whole series open in Lenticular, ready to merge; the two containers can mount the share at different paths.
- On Linux: JPEG export with the reference frame's EXIF, resumable downloads, and exporting more formats of a finished merge later.
- The Mac app is unchanged apart from the version.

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
