<p align="center"><img src="docs/hero.png" alt="Lenticular — handheld super-resolution" width="100%"></p>

<p align="center">
  <b>Shoot a burst by hand. Get one image with more detail than your sensor has.</b><br>
  Lenticular merges 8–20 handheld RAW frames into a single super-resolution image, the way the high-resolution
  modes of newer cameras do, with your own hand tremor doing the sensor shifting.
</p>

<p align="center">
  <a href="https://github.com/au12/Lenticular/releases/latest"><b>Download Lenticular.pkg</b></a> ·
  macOS 14+ on Apple silicon ·
  <a href="#self-hosting-docker-and-unraid">Docker / Unraid (web UI, NVIDIA GPU)</a> ·
  <a href="#shooting-for-lenticular">How to shoot</a> ·
  <a href="#troubleshooting-and-diagnostics">Diagnostics</a>
</p>

<p align="center"><img src="docs/screenshots/how-it-works.gif" alt="A burst stacking: frames arrive, align, a blurry one is left out, and they merge" width="640"></p>

## What it does

| | |
|---|---|
| **Up to 2× linear resolution** | A 30 MP EOS R becomes a ~100 MP image, a 50 MP 5DS R up to ~200 MP, with real recovered detail rather than interpolation. The scale advisor measures how much your hand actually moved and tells you what the burst supports. |
| **Magically lines everything up** | Keypoint matching, a joint bundle adjustment over every frame, a dense sub-pixel refinement of each frame's homography, local motion correction for parallax and lens distortion, then a per-pixel pass that gets every textured patch to within a few hundredths of a pixel. It copes with shakes of hundreds of pixels and a few degrees of rotation, and it evens out the vignetting that moves with the camera. |
| **Never ghosts** | Every pixel of every frame is checked against the reference (or the burst's consensus) before it counts. Passers-by, cars and birds are kept from one frame or erased entirely. Smooth changes, like light shifting during the burst or an overcast sky drifting, are averaged rather than rejected patch by patch, so skies and calm water stay free of blotches and bands. |
| **Long exposure, or frozen** | Water, waves, spray and leaves that keep moving through the whole burst are found and handled as one: frozen as the reference frame saw them, or, with **Smooth moving water**, blended into the silky look of a slow shutter. People and cars passing through stay out either way, and whatever stands still keeps its full detail. |
| **Leaves out what hurts** | Blurry frames, frames from a different moment and frames that won't line up are dropped automatically, each with a plain-language reason. Partly soft frames count less exactly where they are soft. |
| **Crops itself** | The result is trimmed to the area enough frames covered, so there are no ragged edges or half-merged borders. Keep the camera's aspect ratio or lock any other. |
| **Verifies its own work** | After merging, the result is projected back into every frame; tiles where a frame disagrees are re-merged without it. |
| **Sharp, not just clean** | Capture sharpening (Richardson-Lucy deconvolution, calibrated on simulated bursts) undoes the softness the merge itself adds, so the recovered detail shows at 100%. Natural or Crisp, without halos: the result stays within the local range of the original, strong edges get less, flat areas none. Turn it off if you sharpen in your raw editor. |
| **No colour fringes** | The lens's lateral chromatic aberration (red and blue imaged at slightly different sizes than green) is measured on the burst and corrected while the raw samples are gathered, before anything is interpolated, so fine detail towards the corners comes out without magenta and green edges. Colour speckles are cleaned up without letting thin lines take on the colour around them. |
| **Knows a series when it sees one** | Files are grouped by camera, lens, settings and what the frames show, so a pause to re-brace doesn't split a burst. Merge bursts or split one by hand when you know better. |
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

## Install and update

Paste this into Terminal. It downloads the latest installer and opens it, with no Gatekeeper warning (run it again any time to update; it quits Lenticular first):

```bash
curl -fsSL https://raw.githubusercontent.com/au12/Lenticular/main/get.sh | bash
```

Add `-s -- --silent` after `bash` to install without the installer window (Terminal asks for your password).

The installer puts Lenticular in /Applications and the `lenticular` command in /usr/local/bin, then opens the app.

<p align="center"><img src="docs/screenshots/installer.png" alt="The installer" width="560"></p>

Or **[download Lenticular.pkg](https://github.com/au12/Lenticular/releases/download/latest/Lenticular.pkg)** in a browser. Lenticular isn't signed by a paid Apple Developer account, so macOS will say *"Lenticular.pkg" Not Opened*. Click **Done**, open **System Settings → Privacy & Security**, scroll down, click **Open Anyway** next to Lenticular.pkg, and confirm. You only do this once.

Building from source: `./install.sh` (Xcode or the Command Line Tools, plus Rust) builds the same package and opens it.

### Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/au12/Lenticular/main/uninstall.sh | bash
```

Removes the app, the command, settings, debug logs and the installer receipts. Your RAW files and saved merges stay put.

## Self-hosting (Docker and Unraid)

The same engine runs on a Linux server with a web UI: browse your RAW library, open a burst, merge it, and compare the result with a single frame at 100%, from any browser or phone. Merges run on the CPU, or on an NVIDIA GPU (CUDA), which Lenticular checks against the CPU at start-up before trusting it; if the GPU has any problem, the merge finishes on the CPU.

<p align="center">
  <img src="docs/screenshots/web-burst.png" alt="A burst in the web UI: frames, merge settings and formats" width="49%">
  <img src="docs/screenshots/web-result.png" alt="A result at 100%, single frame on the left, the merge on the right" width="49%">
</p>
<p align="center">
  <img src="docs/screenshots/web-library-phone.png" alt="The library on a phone" width="24%">
  <img src="docs/screenshots/web-merges-phone.png" alt="Merges on a phone" width="24%">
  <img src="docs/screenshots/web-result-phone.png" alt="A result on a phone" width="24%">
</p>

**Image:** `ghcr.io/au12/lenticular:latest` (x86-64; one image for CPU and NVIDIA). Port 8090.

| Path | |
|---|---|
| `/photos` | Your RAW files. Read-only is fine. |
| `/output` | Merged files, in the same folder layout as the library (or all together, or next to the RAW files: Settings). |
| `/config` | Settings, merge history, thumbnails, the zoomable previews of recent merges. |

### Unraid

1. Download the template into your user templates (in the Unraid terminal):
   ```bash
   wget -O /boot/config/plugins/dockerMan/templates-user/my-lenticular.xml https://raw.githubusercontent.com/au12/lenticular/main/unraid/lenticular.xml
   ```
2. **Docker → Add Container**, pick **lenticular** under *Template*, set the photo, output and config paths, **Apply**.
3. **NVIDIA GPU** (optional): install the *Nvidia Driver* plugin, switch the template to **Advanced View**, add `--runtime=nvidia` to **Extra Parameters**, and put your GPU's UUID (from the plugin's page) or `all` in **NVIDIA GPU**. **Settings** in the web UI shows the card, its memory and the self-test once it's up. A 4 GB card is enough: frames go to the GPU in bands when a burst doesn't fit.

### Docker Compose

```yaml
services:
  lenticular:
    image: ghcr.io/au12/lenticular:latest
    container_name: lenticular
    ports: ["8090:8090"]
    environment:
      PUID: 1000          # the files Lenticular writes belong to this user and group
      PGID: 1000
      TZ: America/New_York
    volumes:
      - /srv/photos:/photos:ro
      - /srv/photos/Lenticular:/output
      - ./lenticular:/config
    restart: unless-stopped
    # NVIDIA GPU (needs the NVIDIA Container Toolkit):
    # deploy:
    #   resources:
    #     reservations:
    #       devices: [{ driver: nvidia, count: all, capabilities: [gpu] }]
```

| Variable | Default | |
|---|---|---|
| `PUID`, `PGID` | 99, 100 | Owner of the files Lenticular writes (Unraid's nobody:users). |
| `UMASK` | 022 | Permissions mask for new files. |
| `LENTICULAR_GPU` | auto | `off` merges on the CPU even when there's a GPU. |
| `NVIDIA_VISIBLE_DEVICES` | all | Which GPU, with the NVIDIA runtime. |
| `LENTICULAR_PORT` | 8090 | Port inside the container. |
| `TZ` | UTC | Capture times are shown in this time zone. |

### Using the web UI

- **Library** shows your folders. Opening one reads each RAW file's embedded preview once (cached in `/config`) and groups the frames into bursts, as the Mac app does. **Merge** on a burst starts it with your default settings; **Open** lets you leave frames out, pick the reference, split or join bursts, and choose resolution, sharpening, crop, *Smooth moving water* and formats first.
- **Merges** lists what's running and queued (one at a time; each merge runs in its own process, so memory goes back to the system afterwards) and everything finished. A finished merge opens in the viewer: drag the divider to compare with the reference frame (demosaiced at the same scale, with the same sharpening), Fit / 100% / 200%, pinch or scroll to zoom, and the trust overlay shows where frames were left out. Download the files, or export another format later.
- **Settings** holds the defaults, where files go, the GPU and how many merges keep their zoomable previews.
- **From Hyperfocal:** set `HYPERFOCAL_LENTICULAR_URL` in [Hyperfocal](https://github.com/au12/Hyperfocal) to Lenticular's address and its photo menu gets *Send to Lenticular* for a burst. Map the same photo share into both containers; Lenticular matches the paths even when the two mount it at different depths.

If something's off: **Settings** says whether a GPU was found and why it isn't used (no `--runtime=nvidia`, no GPU visible, self-test result); a merge that can't save its files names the folder (check the `/output` mapping and PUID/PGID); the first visit to a big folder reads every file's preview once, with progress, and is instant afterwards; and the container log (`docker logs lenticular`) has the rest.

There's no login: keep it on your LAN or behind your reverse proxy's authentication. A merge of 22 frames from a 30 MP camera at 2× used 4 GB of memory and took 12 minutes on 2 CPU cores, 7 of them in the merge itself; that's the part the GPU takes over (alignment stays on the CPU), and more cores speed up both.

### Behind a reverse proxy

Lenticular runs behind a reverse proxy (Nginx Proxy Manager, SWAG, Caddy, Traefik) under a host name of its own, for example `https://lenticular.example.com`. In Nginx Proxy Manager a plain proxy host is all it takes: forward it to `http://<unraid-ip>:8090` and add your SSL certificate. The live progress stream turns nginx's buffering off and sends a keep-alive every 20 seconds, so it outlasts the proxy's timeout, and downloads stream straight through, resumable, without being spooled to the proxy's disk first.

- It needs a host name of its own: a sub-path (`example.com/lenticular`) doesn't work.
- In Nginx Proxy Manager, WebSockets support isn't needed (leaving it on does no harm). Leave *Cache Assets* off: with it on, browsers can keep the old web UI for up to a day after an update.
- There's no login. If your proxy also serves anything to the internet, give the host an access list that allows only your LAN (for example `192.168.1.0/24`) and denies everything else, then check it from a phone on mobile data: you should get *403 Forbidden*. Keeping the name out of public DNS doesn't do this on its own, since anyone who knows or guesses the name can still ask your proxy for it.
- Nginx Proxy Manager believes the `X-Real-IP` header of any request that arrives from a Cloudflare or Amazon CloudFront address, so a request relayed through either can claim a LAN address and pass an IP-only access list. Unless one of them sits in front of your proxy, set `IP_RANGES_FETCH_ENABLED=false` on the Nginx Proxy Manager container.
- Hyperfocal: set `HYPERFOCAL_LENTICULAR_URL` to the same address.

## Using it

1. Drop RAW files or a folder on the window. Lenticular splits them into bursts by camera, settings and scene; a pause of a few seconds in the same spot stays one burst.
2. Check the frames: click one to leave it out, right-click to make it the reference or to split the burst there. To combine bursts, select them (⌘-click) and choose **Merge** (⇧⌘M).
3. Pick a resolution (Auto is a good default), a crop, and the formats to save.
4. Press **Stack** (⌘↩). Several bursts? **Stack All** queues them.
5. Compare: drag the divider between the single frame and the merge, switch to **100%** or **200%** to see actual pixels side by side (drag to move around; the single frame gets the same sharpening, so it's like for like), and turn on the trust map to see where frames were rejected. Judge sharpness at 100%: at fit-to-window size every image looks alike.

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
- **Moving water** comes out frozen as the reference frame saw it, or turn on *Smooth moving water* for a long-exposure look. The longer the burst lasts, the smoother the water: 20 frames spread over a few seconds give a silky waterfall.

## How it works

```
RAW burst ─► FlashRaw decode ─► sharpness scoring ─► keypoints + matching ─► joint homography solve
          ─► reference choice (largest crop × sharpness) ─► dense refinement + local flow (parallax)
          ─► per-pixel inverse search (alias-guarded) ─► brightness evening (moving vignetting)
          ─► what moves by itself (water, foliage) ─► per-pixel robustness (vs reference or consensus)
          ─► frozen or long-exposure blend where the scene flows ─► scale advice + auto-crop
          ─► lateral chromatic aberration measured ─► anisotropic kernel-regression merge on the GPU
          ─► verify & repair ─► false-colour suppression (brightness-guided) ─► capture sharpening ─► DNG / TIFF / EXR
```

The merge follows *Handheld Multi-Frame Super-Resolution* (Wronski et al., SIGGRAPH 2019) and its open reference implementation (Lafenetre, Facciolo & Eboli, IPOL 2023): every raw Bayer sample of every frame is splatted onto the output grid through an anisotropic Gaussian kernel shaped by the local image structure (sharp across edges, long along them, smooth in flat areas), weighted by how much that pixel of that frame can be trusted. No demosaicing happens before the merge, which is why the result can hold detail no single frame has.

Lenticular adds the parts a desktop tool needs to work on any burst you throw at it: global keypoint alignment with a bundle adjustment across all frames, a dense homography refinement, noise- and alias-aware local flow followed by a per-pixel inverse search (in the spirit of DIS optical flow) that refuses to chase aliases, sharpness weighting per region, exposure matching and a smooth per-frame brightness correction for vignetting that moved with the camera, lateral chromatic aberration correction inside the merge, a reference fallback that widens smoothly where few frames agree, hot-pixel removal, auto-crop, a scale advisor, a verify-and-repair pass, false-colour suppression and capture sharpening.

Super-resolution lives or dies on alignment: a residual error of a few tenths of a pixel either blurs the merge or makes the robustness model reject the frame there, and the result falls back to the reference frame's own resolution — cleaner, but no sharper. On a real 10-frame handheld burst with parallax and a 280-pixel shake, the per-pixel pass cut the typical misalignment on the subject by 3–6×, which let all ten frames contribute instead of four.

The engine (`LenticularCore`) is plain Swift with no Apple frameworks, tested on synthetic bursts with known ground truth (a resolution chart over a dusk landscape, with optional parallax, moving objects, blurry and foreign frames): a 14-frame burst reconstructs at 2× about 9 dB above upscaling the best single frame, and the finest bar groups that alias in every frame resolve cleanly.

## Command line

```bash
lenticular stack ~/Pictures/burst-0412 -f dng,tiff16 -s auto
lenticular stack IMG_*.CR3 --aspect 3:2 --remove-moving -o ~/Desktop/out
lenticular stack ~/Pictures/waterfall --smooth-motion   # flowing water like a long exposure
lenticular info ~/Pictures/burst-0412          # metadata, burst grouping and why each burst ends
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
| `server/` | The Linux server (its own package): Hummingbird web server and API, worker processes, the CUDA merge (`LenticularCUDA`: the kernel is compiled at run time by NVRTC, and tested on the CPU), and the web UI in `web/`. |

CI (GitHub Actions, Apple silicon) runs the tests, builds the app and the installer, installs it like a user would, checks the Metal merge against the CPU, takes the screenshots above and publishes the package. On Linux it runs the engine and server tests (the CUDA kernel compiled for the CPU and checked against the CPU merge, and compiled by NVRTC for real GPUs), builds the Docker image, smoke-tests it and publishes it to GHCR.

The server builds on Linux with Swift 6.1, libturbojpeg and Rust:

```bash
scripts/build_flashraw.sh
cd server && swift build -c release && swift test
LENTICULAR_PHOTOS=~/Pictures LENTICULAR_OUTPUT=/tmp/out LENTICULAR_CONFIG=/tmp/conf .build/release/lenticular-server
```

## Credits

- B. Wronski, I. Garcia-Dorado, M. Ernst, D. Kelly, M. Krainin, C.-K. Liang, M. Levoy, P. Milanfar. *Handheld Multi-Frame Super-Resolution.* ACM TOG 38(4), 2019.
- J. Lafenetre, G. Facciolo, T. Eboli. *Implementing Handheld Burst Super-Resolution.* IPOL 13, 2023.
- [FlashRaw](https://github.com/ybouane/flashraw) for RAW decoding (MIT / Apache-2.0).

MIT licensed.
