**Lenticular 1.0** — handheld multi-frame super-resolution for RAW bursts on Apple silicon.

Download **Lenticular.pkg** below and open it. It installs the app in /Applications and the `lenticular` command in /usr/local/bin, then opens Lenticular.

- Drop 8–20 handheld RAW frames (Canon CR3/CR2 and most other formats); get one image with up to twice the linear resolution
- Sub-pixel alignment (keypoints, joint bundle adjustment, dense refinement, local parallax correction), blurry and mismatched frames left out automatically
- Per-pixel robustness: moving people, cars and leaves never ghost; optional erase-moving-objects mode
- Automatic crop so no ragged edges are left; aspect-ratio lock
- GPU merge (Metal) verified against the CPU reference on first use
- DNG (linear and mosaic), 16-bit TIFF (ProPhoto RGB, Display P3), 32-bit float TIFF, OpenEXR, JPEG and HEIF
- Debug mode: Help › Export Diagnostics writes logs, telemetry and crash reports into one file
