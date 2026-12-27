# VR-reversal (unvr-mpv)

Uses mpv and a Lua plugin to play a 3D side-by-side VR video as a flat 2D
video: look around and zoom within the video with the mouse or keyboard, and
optionally log the "head" motions to a file for later rendering out to a
regular 2D video with ffmpeg.

Fork of [dfaker/VR-reversal](https://github.com/dfaker/VR-reversal) with
Linux launcher support, optional GPU decode acceleration, and portability
fixes.

![Example output](https://github.com/dfaker/VR-reversal/blob/master/example.gif?raw=true)

# Requirements

- [mpv](https://mpv.io/) built against a reasonably recent FFmpeg. The plugin
  needs the `v360` filter with the `reset_rot` option (FFmpeg >= 4.4). If mpv
  reports `AVOption 'reset_rot' not found`, your mpv/FFmpeg is too old.
- [ffmpeg](https://ffmpeg.org/) on PATH - only needed to render the recorded
  sessions to 2D video files, not for viewing.

# Installation

## Linux

Install mpv and ffmpeg from your distribution, then clone this repo:

```sh
# Debian/Ubuntu
sudo apt install mpv ffmpeg
# Fedora (RPM Fusion enabled)
sudo dnf install mpv ffmpeg
# Arch
sudo pacman -S mpv ffmpeg

git clone https://github.com/llucis/unvr-mpv.git
cd unvr-mpv
```

Play a video through the wrapper script:

```sh
./vr-reversal.sh videoFile.mp4
```

The wrapper:

- launches mpv with the plugin enabled (no mpv config changes needed);
- auto-detects a GPU (NVIDIA or a `/dev/dri` render node) and enables
  hardware *decoding* (`hwdec=auto-copy`) when one is present - pass
  `--no-hwdec` to disable, or `--hwdec MODE` to force a specific mode;
- accepts an alternative player binary with `-p /path/to/mpv` or the
  `MPV_BIN` environment variable (useful for flatpak or custom builds);
- passes all other arguments straight to mpv, so multiple files, playlists
  and extra mpv options work as usual;
- with no file arguments, opens an idle mpv window you can drag videos onto.

Run `./vr-reversal.sh --help` for the full usage text.

Set `recordings_dir` and `render_dir` to choose the output folders
(see [Recording and rendering](#recording-and-rendering)).

Alternatively, to enable the plugin inside your regular mpv setup, copy
`360plugin.lua` into `~/.config/mpv/scripts/` and
`script-opts/360plugin.conf` into `~/.config/mpv/script-opts/`, then press
`v` in any mpv session to toggle it (or set `enabled=yes` in the conf to
always start active).

## Windows

- `vr-reversal.bat` looks for mpv in this order: the `MPV_BIN` environment
  variable (full path to `mpv.exe`), an `mpv.exe` next to the .bat, then
  `mpv.exe` on PATH. If mpv is installed elsewhere, point `MPV_BIN` at it
  once with e.g. `setx MPV_BIN "D:\video\mpv\mpv.exe"`.
- If mpv cannot be found, the console window stays open with an error
  message instead of closing silently.
- Run `vr-reversal.bat` and drag videos onto the mpv window, or drop a video
  file directly onto the .bat.

To get a Desktop shortcut you can drop videos onto:

```powershell
powershell -ExecutionPolicy Bypass -File create-windows-shortcut.ps1
```

This creates "VR Reversal.lnk" on your Desktop pointing at
`vr-reversal.bat` (a ready-made .lnk cannot ship in the repo because
shortcuts embed absolute local paths). Dropping a video file on the shortcut
starts a session with the plugin enabled.

To enable GPU decode acceleration on Windows, set the `VR_HWDEC`
environment variable before launching, e.g. `set VR_HWDEC=auto-copy` (or
`d3d11va-copy`, `nvdec-copy`).

# GPU acceleration

## NVIDIA exports

The optional `gpu/unvr-gpu` helper uses NVDEC, a CUDA kernel that projects
the cropped region directly, and H.264 NVENC (preset P4, CQ 17). FFmpeg
muxes the video with the first audio track, if present, as 192 kb/s AAC.
Temporary video storage is required in the output folder.

With the helper installed, **Render**, newly generated conversion scripts
and `./unvr` try NVIDIA automatically. If initialization or rendering fails,
they use the saved FFmpeg command. Existing scripts retain their original
commands. To accelerate an older recording, run `./unvr` on its log.
Set `gpu_render=no` for CPU exports from the viewer. For individual logs,
`--backend cpu` forces FFmpeg and `--backend nvidia` disables fallback.

The GPU path supports NVDEC-compatible 8-bit YUV 4:2:0 (limited or full
range) half-equirectangular
VR180, SBS (either eye) or top/bottom (first eye), Flat or Stereographic
2D output, and centered crops. Other formats use FFmpeg. Projection geometry
follows [FFmpeg v360](https://github.com/FFmpeg/FFmpeg/blob/n8.1/libavfilter/vf_v360.c).

Build once in MSYS2 UCRT64 with Python 3, g++, the CUDA toolkit
(`CUDA_PATH` including NVRTC), and FFmpeg development libraries installed.
Run from the checkout with the UCRT64 bin directory on PATH:

```sh
python gpu/build.py
```

The executable is local to this checkout. Rebuild after changing the CUDA
kernel or upgrading the FFmpeg library ABI. The launchers need Python on
PATH for accelerated exports. The helper checks for a usable CUDA device
and initializes the hardware codecs at render time.

On Windows, the launcher prioritizes the MSYS2 UCRT64 bin directory for
Python, FFmpeg and their runtime DLLs. It checks `C:\Prog\msys2\ucrt64\bin`
and `C:\msys64\ucrt64\bin`. For a different installation, set
`UNVR_UCRT64_BIN` to its UCRT64 bin directory. Standalone conversions
also check the directory containing Python. These PATH changes apply only
to the launched processes. Newly generated conversion batch files set
their own PATH before running Python or FFmpeg, including when opened
directly from Explorer. They remember the recording session's UCRT64
directory unless the calling environment sets `UNVR_UCRT64_BIN`.

## Live preview

The live preview uses FFmpeg's CPU v360 filter. Video decoding can
be offloaded using mpv's copy-back hardware decoding
modes (`auto-copy`, `nvdec-copy`, `vaapi-copy`, `d3d11va-copy`, ...).
Copy-back is required: non-copy modes keep frames in GPU memory where the
CPU filter cannot reach them and playback fails with a filter format error.
For that reason the plugin normalizes `hwdec=yes/auto` to `auto-copy`, and
defaults to `hwdec=no` (the historic safe behavior) unless you or the
launcher scripts opt in.

This also works in headless or remote sessions (VNC, X forwarding):
NVDEC/VAAPI decode does not need the display, so GPU decode acceleration is
available even when the video output itself falls back to software
rendering.

The plugin option is exposed like any other script opt:

```sh
mpv --script=360plugin.lua --script-opts=360plugin-enabled=yes,360plugin-hwdec=auto-copy videoFile.mp4
```

# Controls

## Window toolbar

Start with **Flat at 90 degrees** for ordinary viewing. For a wider view
with people near the edges, try **Stereographic**. Click either button
to compare them at the same zoom. Hover over a projection for its trade-off.

The suggestion on the right reads **Keep** or **Try**. Click it to apply
the suggested output. The viewer never switches automatically. It recommends
Flat up to a 90-degree diagonal in the visible flat view and Stereographic
above that. The estimate accounts for a centered portrait crop, which
removes the outer edges. It uses the same flat reference for all projections
and does not analyze video content or detect the source format.

The first row controls playback, zoom, centering, eye selection, portrait
crop and motion recording. **More** shows the source settings, stereo
output modes, specialty projections and preview resolution. Press `?`
for a shortcut guide or `T` (Shift+t) to hide or show the toolbar.

The toolbar reserves space inside the window, reducing the displayed
picture size. It hides in fullscreen, with mpv's built-in controller
enabled (`360plugin-osc=yes`), or with `--keepaspect=no`. The toolbar
does not appear in rendered clips. Set `toolbar=no` to start with it
hidden or `start_fov=110` to restore the previous zoom in
`script-opts/360plugin.conf`. With the launchers, you can also pass
`--script-opts-append=360plugin-start_fov=110`.

## Keyboard and mouse

When the player is started, if the script is automatically enabled, you'll be
looking straight forwards. If not type:

- `v` to toggle the main feature on or off.

The preview starts near 480p (768x432; configurable via the `start_height`
option, snapped to 108px steps). Press `y` to increase the preview quality,
`h` to reduce it again. This only affects the live preview - recorded
sections always export at 1080p height.

- `y` increase resolution
- `h` decrease resolution

Control where you're looking with the mouse:

- MouseLook: click anywhere in the video and your mouse position will control
  the camera, click again to stop mouse control
- MouseScroll: zoom in and out

or alternately look around with these keys:

- `i`,`j`,`k`,`l` look around
- `u`,`o` roll head
- `=`,`-` zoom
- `TAB` center view

Additional controls:

- `t` switch the eye you're looking through between left and right
- `e` switch the video scaler
- `x` cycle vertical (portrait) crop: off -> 3:4 -> 9:16 -> 2:3 -> 1:1 -> off
- `g` toggle mouse smoothing
- `n` start / stop logging head motions to file (for later rendering)
- `?` display reminder of keyboard and mouse controls

Advanced projection controls:

Match the input projection to the file. For side-by-side, half-equirectangular
VR180 use the defaults (`hequirect`, 180 degrees, SBS). For a full
equirectangular stereo 360 source use `equirect`, 360 degrees and the
file's stereo layout. Use `fisheye` only for a corresponding lens image.
Leave the other input projections alone unless the source uses that mapping.

- `r` toggle stereo mode between top/bottom and side-by-side
- `b` cycle input fov bounds between 180, 360 and 90
- `1` cycles the **Source** mapping through `hequirect`, `equirect`,
  `fisheye`, `pannini`, `cylindrical` and `sg`. A mismatch can warp the
  image. **More > Reset VR180** restores `hequirect`, 180 degrees and
  side-by-side input while preserving your zoom, crop and output view.
- `2` cycle through output projections: flat -> sg -> pannini ->
  cylindrical (see "Zoom, FOV and distortion" below for the trade-offs)
- `p` cycle through 2D output modes including flat 2D, reprojected side by
  side and anaglyph modes

Most of the standard default mpv controls are maintained:

- `Arrow keys` seek through video
- `SPACE` pause
- `f` fullscreen toggle
- `9`,`0` or `/`,`*` volume up and down
- `m` mute
- `q` quit

You can configure the default keybindings in the `script-opts/360plugin.conf`
file, or override them in your `input.conf` file as usual.

# Zoom, FOV and distortion

The zoom controls (`=`/`-` or the mouse wheel) use a 30-150 degree scale
based on the diagonal of the full 16:9 Flat view. Zooming in narrows the
field of view. The camera position stays fixed.

With a portrait or square crop, Flat and Stereographic (SG) match the
vertical angle along the center of the frame. The toolbar shows this
angle with a **V**. For example, at 127 degrees with a 3:4 crop, both
views cover about 89 degrees vertically. SG uses a 159.4-degree diagonal
before cropping to achieve that framing. The sides and corners still
differ between projections. With the crop off, SG uses the displayed
diagonal directly.

If people look warped, the distortion has two independent sources:

1. Projection distortion - tweakable. The default output projection is
   `flat` (rectilinear): straight lines stay straight, but radial
   stretching grows steeply with FOV, smearing objects near the frame
   edges. At `d_fov=110` this is visible; at 130+ it is
   severe; below about 70-80 it is nearly gone. Counterintuitively,
   zooming *in* reduces distortion and zooming *out* adds it, and a
   subject looks most natural centered, worst in a corner at wide FOV.
2. Baked-in capture distortion - not tweakable. VR content is shot with
   fisheye lenses at close range and mastered for headset viewing; a
   subject very close to the camera has real close-range perspective
   exaggeration recorded in the pixels, which no reprojection can undo.

To compensate for (1):

- Keep `d_fov` in the 70-100 range and keep the subject centered.
- Cycle the output projection with `2`:
  - `flat` (rectilinear) keeps straight lines straight.
  - `sg` (stereographic) reduces edge stretching at wider angles.
    Straight lines can bow.
  - `pannini` is a specialty wide view that keeps verticals straight.
    Zoom responds differently in this mode.
  - `cylindrical` suits panoramas. Horizontal lines away from the
    horizon curve.

Each recording uses the output projection and crop selected when it
starts. Switching projections during recording changes the preview only.
Start a new section to record a different projection.
Note that mouse-look panning at wide FOV always shows some "swimming" at
the frame edges regardless of projection - that is inherent to
reprojecting a sphere onto a flat frame.

# Vertical (portrait) crop

Press `x` (configurable as `vertical_crop`) to crop the projected 2D view to
a portrait aspect - a centered cut of the normal 16:9 projection, useful for
producing vertical clips. The key cycles through the aspect list from
`vertical_aspects` in the config (default `3:4,9:16,2:3,1:1`) and back to
off. Recording honors the crop: sections recorded with a crop active export
as vertical video at 1080p height (9:16 -> 608x1080, 2:3 -> 720x1080,
3:4 -> 810x1080, 1:1 -> 1080x1080) - exactly the view you saw.

Notes:

- The export frame size is fixed when a recording section starts (video
  streams cannot change size mid-file), so changing the crop while a section
  is recording does not affect that section; press `n` twice to start a new
  section with the new crop.
- The crop only applies in the flat 2D output mode, not in the side-by-side
  or anaglyph output modes.
- When setting `vertical_aspects` on the mpv command line, note that commas
  separate script opts; use the config file for multiple aspects, or pass a
  single one, e.g. `--script-opts=...,360plugin-vertical_aspects=9:16`.

# Recording and rendering

## Output folders

Both launchers use the repository's `script-opts/360plugin.conf` as the
only plugin configuration file. Edit it in the same checkout as the
launcher and restart the viewer. Use unquoted paths. For example,

```ini
recordings_dir=D:/Video/unvr-recordings
render_dir=D:/Video/unvr-rendered
```

- `recordings_dir` holds motion logs and conversion scripts.
- `render_dir` holds the rendered MP4 files.
- Either blank setting uses mpv's working directory. Relative paths also
  start there. The Windows launcher uses the folder containing the batch
  file. The Linux launcher uses the directory where it was started.
- Launcher and command-line script options take precedence. The launchers
  ignore the copy of `360plugin.conf` in mpv's configuration directory.
  Loading the plugin directly without a launcher uses mpv's normal
  script configuration.

Missing directories are created
as needed. Changes apply to future recordings. Saved commands retain their
original output paths.

## Record and render

At the end of a video, recording stops automatically. The launchers
advance through playlists and pause on the last frame of the final clip.
You can click **Render**, seek back, drop another video, or press `q` to quit.

1. Frame the view and click **Record** or press `n`. The timer follows
   playback time. The log stores camera movements, so keep the source
   video available.
2. Click **Stop** or press `n` again. Each section gets a
   `{videoFilename}_3dViewHistory_{N}.txt` log. Numbering skips existing
   logs and MP4 files.
3. Click **Render** to export the most recently stopped section in this
   player session. Keep mpv open until FFmpeg finishes. The button reads
   **Busy** during export. An interruption can leave a `.part.mp4` file.
   The final filename remains available for a retry.
4. Click **Logs** to open the recordings folder. To render all missing
   clips from a session, run its `convert_3dViewHistory.bat` on Windows
   or `convert_3dViewHistory.sh` on Linux/macOS. A new player session
   uses a numbered script if the name is taken. Each stopped section is
   added immediately. Quitting also closes an active section.

FFmpeg must be on PATH. Output files are named
`{videoFilename}_2d_{NNN}.mp4` (1920x1080 before cropping). The CPU
fallback uses CRF 17 and preset slower. Existing MP4 files are skipped. To replace a render,
move the previous file first.

For an individual saved log, the MSYS2 wrapper requires Python 3 and
accepts Windows and UNC paths. Use `--print` to inspect the saved FFmpeg command.

```sh
./unvr "/d/Video/unvr-recordings/video.mp4_3dViewHistory_1.txt"
./unvr --print "/d/Video/unvr-recordings/video.mp4_3dViewHistory_1.txt"
```

# License

See [LICENSE](LICENSE). Original work by [dfaker](https://github.com/dfaker).
