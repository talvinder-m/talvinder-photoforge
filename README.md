# PhotoForge

A private, on-device photo and video manager for macOS. Use it with Apple Photos, or keep your own PhotoForge libraries on any drive. It finds duplicates, groups faces into people, plays almost any video format, and edits photos without ever touching your originals.

**Download:** [Latest release](../../releases/latest) → `PhotoForge-1.0.x.zip`
Universal app that runs natively on Intel Macs and on every Apple silicon Mac (M1, M2, M3, M4, M5). Requires **macOS 14 Sonoma or later**, which every Apple silicon Mac can run.

## Install

The same download works on every Mac: Intel Macs and Apple silicon Macs (M1, M2, M3, M4, M5), on macOS 14 Sonoma or later, including the newest macOS. It runs natively on each, with no Rosetta needed, and tunes itself to the Mac it's on.

1. Download the zip from the latest release and double-click it to unzip.
2. Drag **PhotoForge.app** into your **Applications** folder.
3. **First launch only.** The app isn't notarized with a paid Apple Developer ID, so macOS blocks it the first time:
   - **macOS 15 Sequoia and later (including the newest macOS):** double-click PhotoForge and click **Done** on the warning. Then open **System Settings › Privacy & Security**, scroll down to the "PhotoForge was blocked" message, click **Open Anyway** and confirm with your password or Touch ID.
   - **macOS 14 Sonoma:** right-click (or Control-click) PhotoForge › **Open** › **Open**.
   - **Alternative, any version:** in Terminal, run `xattr -dr com.apple.quarantine /Applications/PhotoForge.app`, then open it normally.
4. Click **Connect Apple Photos** and allow access, or create or open a PhotoForge Library.

Each new build is a new unsigned version, so after an update macOS may ask again: repeat step 3 and allow Photos access again. Your libraries and analysis are kept, and nothing is rescanned.

## What it does

| Area | What you get |
|---|---|
| **Libraries** | As many libraries as you like, each with **its own database**, switchable from the sidebar without restarting. **Apple Photos** (through Photos). **PhotoForge Libraries**: your own library on any drive, independent of Apple Photos. Drag in or import photos and videos; duplicates are skipped. It can **copy your Apple Photos library** into one, carrying over names, categories, faces and people so nothing is rescanned. **Other Photos/iPhoto libraries and folders** are read directly and never modified. |
| **Keeps your work** | Library data lives outside the app. Installing a new version never needs a rescan, and the database is backed up automatically before an upgrade. Move a library's data to another drive, back up and restore from Settings. See [docs/LIBRARY_FORMAT.md](docs/LIBRARY_FORMAT.md). |
| **Names & albums** | Rename one photo or thousands at once, by pattern (`Farm Visit {date} {n}`), find & replace, or prefix/suffix. Sort and **group by name**. In a PhotoForge Library the files are renamed too; in Apple Photos the name can also be written as the photo's Title. **My Albums**: your own albums and folders in any library. |
| **Videos** | A **Videos** section, duration badges, and a player window. Apple's hardware-accelerated player handles MP4/MOV/M4V; the bundled **VLC engine** plays everything else (MKV, AVI, WMV, FLV, WebM, MPEG-TS, 3GP, …). |
| **This Mac** | On first launch (and if the hardware changes) PhotoForge checks the processor, cores, memory, GPU and Neural Engine and tunes itself: parallel analysis, text-recognition accuracy, image sizes, thumbnail cache, and whether AI runs on the Neural Engine. Settings › This Mac shows the result, with a Battery saver / Maximum speed override. |
| **Sharing with other apps** | An optional, read-only, token-protected API on this Mac only, so other software can use a library with your permission. See [docs/API.md](docs/API.md). |
| **Library view** | Photos grouped into month or year sections, each with its own grid and a pinned header. Resizable, hideable preview pane. Favorites, screenshots, and a blurry-photo finder. ⌘-click to select several. |
| **Categories** | Documents, Receipts & Bills, Screenshots, WhatsApp, Social Media, QR & Barcodes and Camera Photos, from Apple's on-device image classification, page detection, text recognition and barcode detection, plus file names and camera data. Each photo shows *why* it's in a category, and you can add or remove it (remembered). **Search** finds text inside photos (e.g. an invoice number) and file names. |
| **Folders & Albums** | An expandable sidebar tree: your Photos albums, folders and smart albums; the folder hierarchy of iPhoto libraries and folders; albums of other Photos libraries; otherwise Year › Month. |
| **Slideshow** | Full-screen slideshow of any view (folder, album, category, person, search results) or of the selected photos. Crossfades, ←/→, Space, interval, shuffle, repeat, Esc to exit. |
| **Windows** | The editor and upscaler open as separate windows that stay on top (pin button to release), size themselves to your screen, and fold the adjustment panel over the photo when the window is narrow. |
| **iCloud** | Its own sidebar section: *iCloud Photos* (stored in iCloud, not downloaded to this Mac) and *Shared Albums*. "On This Mac" shows only what's stored locally. |
| **AI upscale to 2K** | Upscale to 2K (2048 px) or Full HD with **AI Detail** (FSRCNN, recommended) or **AI Strong** (Real-ESRGAN, for very small or soft images). Compare against standard resizing at 100% on any part of the photo. Saves as a new photo or exports; the original is kept and the model used is recorded. Runs on the GPU through Metal via Core ML. |
| **Analysis** | A background scan you can pause, resume or stop. It slows down on battery or when the Mac is hot, and resumes where it left off after quitting. |
| **Duplicates** | Two groups in the sidebar: **Exact Duplicates** (identical files) and **Near Duplicates** (resized, re-saved or lightly edited copies), with **Burst Shots** and **Similar Shots** as sub-sections of Near Duplicates. Side-by-side comparison with sharpness, exposure, noise, size and favorite status. An explained "Best" recommendation, plus "not similar" and "exclude" feedback that's remembered. |
| **Safe removal** | Nothing is deleted from the duplicates screen. Photos you don't keep go to a **Removal Queue**. Deleting from there needs your confirmation *and* Photos' own prompt, and moves photos to Recently Deleted (recoverable for 30 days). |
| **People** | Faces are detected and grouped on your Mac, and groups stay "Possible Person" until you name them. **Tag faces yourself**: in the preview pane turn on *Show & tag faces*, click a face and type a name, or drag a box around a face that was missed. PhotoForge immediately gathers that person's other photos and offers "Is this …?" suggestions to accept or reject. Settings › Face data lets you rename, merge or delete people and re-detect faces. You can merge people, mark "Not this person" (remembered for future grouping), hide people, work through a review queue for uncertain faces, and adjust grouping strictness. |
| **Editor** | Non-destructive exposure, contrast, highlights, shadows, whites, blacks, temperature, tint, vibrance, saturation, clarity, dehaze, sharpening, noise reduction, vignette and grain, plus straighten, aspect crop and flip. Includes before/after and side-by-side views, undo/redo, and revert. **Save as New Photo** adds the edit to a "PhotoForge Edits" album and keeps the original. **Export** writes JPEG, HEIC, PNG or TIFF, with options to keep or strip metadata and remove location. |
| **AI editing** | The editor's tools: **Enhance** (one-click; fine sliders under More options), **Restore** (repair fading, dust and scratches; sharpen blurry faces with GFPGAN; colourise black-and-white photos), **Remove** (paint over something and it disappears — LaMa or MI-GAN), **Fill & Extend** (paint an area and describe what goes there, or make the photo wider or taller — Apple silicon), **Background** (see-through, a colour, another photo, or portrait blur), **Combine** (add a person or object from another photo, with matched lighting and a shadow) and **Crop**. Unlimited undo; hold Space for the original. **Edit Selected** applies edits to many photos at once. |
| **Create** | Select photos and choose **Create**: **Collage** (layouts for 2–12 photos, spacing, rounded corners, caption), **Panorama** (overlapping shots in any order), **HDR** (bracketed shots), **Best Group Shot** (everyone's best face from a burst), **Compose with AI** (the people and things from several photos placed into one scene; on Apple silicon the AI blends the scene around them), and **Poster / Wallpaper** (layouts, looks, real text, PDF export with editable text, set as desktop picture; AI painting styles on Apple silicon). |
| **Poster Set** | Pick one photo and choose **Posters** (under the preview, in the toolbar, or right-click → *Poster Set…*). PhotoForge paints it as illustrated posters, and every card has a style menu. Add up to eight. Styles: **Street Mural**, **Pop Sticker**, **Riso Print**, **Comic Pop Art** (Ben-Day dots, thick ink, burst title, speech bubble), **City Pop** (80s Japanese sunset with palms and neon grid), **Cyber Neon** (glowing skyline with RGB glitch and scanlines), **Riso Multi-Exposure** (two exposures overprinted in pink and teal, street-poster folds), **Anime End Screen** (soft cel colours, bloom, light leak, letterbox and subtitles), **Riso Indie** (two fluorescent inks, misprinted gig poster) and **Cartoon Character** (the face becomes a cartoon: smooth cel shading, ink outline, bigger eyes with sparkles, rosy cheeks, sticker outline). The words are real text: change the title, side words, tagline or add a signature and the posters update straight away. Save one or all, export a PDF where the text stays editable text, or make an **animated version**: the photo paints itself into the poster, then the poster “boils” like hand-drawn animation; Cartoon Character, City Pop and Cyber Neon also bounce and sway (MP4 or GIF). Works on every Mac, no download, nothing leaves the computer. Photos in the private review can't be used. |
| **Zoom** | Pinch on a trackpad (or ⌘-scroll, or the − / Fit / + buttons) to zoom the preview, the space-bar view and the editor. Two fingers move around when zoomed; **+ − 0** work on the keyboard. |
| **Animate** | **3D Motion** (the camera glides; near things move more than far ones), **Living Photo** (paint what should move — water, sky — and choose a direction; seamless loop) and **Morph** (one photo turns into the next). Save as a video in the library, or export MP4 or GIF. |
| **AI safety** | Everything runs on this Mac; photos are never uploaded. Results are saved as new copies marked “AI edited”; originals are never changed. Creating from a description refuses sexual requests, never repaints people, never changes what people wear and never swaps faces; every generated result is checked by two safety models and discarded if flagged. AI models download once, on first use. |
| **Private review** | Off by default (turn it on in Settings). When on, it finds photos with nudity or a lot of bare skin, on this Mac only, and lists them in one sidebar section under a name you choose (default “Skin”). Review them full size (Space), take out anything flagged by mistake (“Not Skin”, remembered), then copy or move them to a folder, or delete them. Choose how broad the detection is in Settings. While it is on, these photos are left out of slideshows started elsewhere, the Create menus and the local API, and are never shared with other apps. Turn it off and nothing is held back: every photo can be edited, enhanced and used for posters. The detector makes mistakes both ways, so review before deleting. |
| **Privacy** | Everything runs locally, with no network use and no analytics. Face data is encrypted at rest. One click deletes all face data, or all PhotoForge data. An optional activity log shows what the app did. |

## How accurate is it?

The build pipeline measures accuracy on every build:

- **Face grouping** uses OpenCV's **SFace** model (Apache-2.0), converted to Core ML and verified against the original to cosine 1.000000.
  - On a Labeled Faces in the Wild sample (12 people, 96 photos), it told same and different people apart with **100% pairwise accuracy**.
  - Grouping ran at **100% precision**. Uncertain faces go to the review queue instead of being guessed.
- **Duplicate detection:**
  - Perceptual hashes ignore exposure changes (0 bits moved in the self-test) and separate different scenes by 20+ bits.
  - Exact duplicates are confirmed by SHA-256 of the original files.
  - "Similar shot" grouping uses Apple Vision feature prints with deliberately high thresholds. Tune it with **Settings › Matching strictness**.

### Reading other libraries

Apple's Photos framework only gives apps access to the *System* Photo Library, so PhotoForge reads other libraries directly from their files:

- **Photos libraries (macOS 10.15+):** the database is copied, and the copy is read. Photos whose originals are only in iCloud are shown from the library's own preview files.
- **iPhoto and older Photos libraries:** read as a folder of image files (their `Masters` folder), using camera dates from the photos' EXIF data.
- **Any folder:** every image inside, including RAW, HEIC and PNG files.

Deleting and saving edits back only work for the System Photo Library. For other libraries, use **Export**.

If macOS blocks access to a library, add PhotoForge under System Settings › Privacy & Security › Full Disk Access.

### Upscaling quality

Measured by the build pipeline on 24 real photos. Each photo was shrunk and then brought back to its original size:

| Method | ×2 fidelity (PSNR) | ×2 sharpness vs original | ×4 fidelity | ×4 sharpness |
|---|---|---|---|---|
| AI Detail (FSRCNN) | **37.1 dB** | **99%** | **29.4 dB** | 56% |
| AI Strong (Real-ESRGAN) | 28.0 dB | 578% (over-sharpened) | 26.0 dB | 235% |
| Standard (Lanczos) | 36.5 dB | 70% | 28.6 dB | 26% |

FSRCNN is the most faithful and restores sharpness. Real-ESRGAN adds strong synthetic detail, so compare before saving. On an Intel Mac, FSRCNN takes about a second per photo; Real-ESRGAN can take a minute or more for large photos.

## Not in this version

- **Fill & Extend, AI blending and AI styles on Intel Macs.** The image-generation model would take many minutes per picture there; every other AI tool works on Intel.
- **Natural-language search**, and videos in duplicate detection or face grouping.
- **macOS 13 and older.** The app uses frameworks introduced in macOS 14. Every Apple silicon Mac (M1–M5) can run macOS 14 or later.
- **Notarized, Keychain-backed builds.** These need an Apple Developer ID. For ad-hoc builds, the face-data encryption key is stored in a protected file (0600 permissions) in the app's data folder, because the Keychain would prompt after every update.

## Third-party components

- **VLCKit** (VideoLAN), LGPL-2.1, is bundled unmodified as a dynamic framework in `PhotoForge.app/Contents/Frameworks`. Its source code is at https://code.videolan.org/videolan/VLCKit.
- **SFace** (OpenCV Zoo), **FSRCNN** and **Real-ESRGAN compact** models are converted to Core ML at build time.
- **LaMa** (Apache-2.0) and **MI-GAN** (MIT) inpainting models are converted to Core ML and downloaded on first use of Remove.
- **GFPGAN v1.4** (Apache-2.0) and the **SIGGRAPH 2017 colorization** model (BSD-2-Clause) are converted to Core ML and downloaded on first use of Restore.
- **Depth Anything V2 Small** (Apache-2.0, Apple's Core ML version) is downloaded on first use of 3D Motion.
- **Stable Diffusion 1.5** (CreativeML OpenRAIL-M, Apple's Core ML version) is downloaded from Hugging Face on first use of Fill & Extend, AI blending or AI styles. The Swift code that runs it comes from apple/ml-stable-diffusion (MIT; see `Sources/PFDiffusion`).
- **OpenNSFW** (Yahoo, BSD-2-Clause; weights via opennsfw2, MIT) is converted to Core ML at build time for the private review.
- **GRDB** (MIT) is used for the database.

## For developers

```
Package.swift                 Swift 6 toolchain, Swift 5 language mode; 9 library modules + app
Sources/PF*                   engine modules (see docs/ARCHITECTURE.md)
Sources/PhotoForgeApp         SwiftUI app, analysis job, self-test and face-calibration modes
scripts/package_app.sh        universal .app + zip (ad-hoc signed)
tools/convert_sface.py        SFace ONNX → Core ML, verified against ONNX Runtime
tools/lfw_sample.py           CI-only face calibration set (never shipped)
.github/workflows/build.yml   build → 31 unit tests → package → self-test (arm64 + x86_64) → face calibration → release
```

Every push to `main` runs the full pipeline on a GitHub-hosted Mac. A release is published only if the build, the tests and the packaged-app self-test all pass. Logs are pushed to the `ci-results` branch.

Build locally with Xcode 16+ using `swift build`, `swift test`, and `scripts/package_app.sh`. Run `PhotoForge.app/Contents/MacOS/PhotoForge --selftest` to check an installed copy.
