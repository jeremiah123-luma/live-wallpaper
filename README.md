# Live Wallpaper

**Animated pixel-art wallpapers for your Mac, by [Lukyan Art](https://www.instagram.com/lukyan_illustrations/).** Eleven 4K scenes, from Gethsemane to the Three Wise Men, play behind your desktop icons and change every 15 minutes.

### ⬇️ [Download Live Wallpaper for Mac](https://github.com/jeremiah123-luma/live-wallpaper/releases/latest/download/LiveWallpaper.dmg)

Free · macOS 13 or later · Apple Silicon and Intel

## Install (about a minute)

1. **Click the download link above.** `LiveWallpaper.dmg` lands in your Downloads folder.
2. **Double-click `LiveWallpaper.dmg`.** A window opens with the Live Wallpaper app and an Applications folder.
3. **Drag Live Wallpaper onto the Applications folder.** Then close that window. (You can drag the disk image to the Trash.)
4. **Open Live Wallpaper** from your Applications folder or Launchpad.
5. **The first time, macOS will stop it** with a message like *"Live Wallpaper" Not Opened* or *Apple could not verify "Live Wallpaper" is free of malware*. That's because the app isn't registered with Apple (it costs $99 a year), not because anything is wrong. Click **Done** (not Move to Trash), then:
   - Open **System Settings** (the gear in your Dock, or Apple menu  → System Settings).
   - Click **Privacy & Security** in the sidebar.
   - Scroll down to the **Security** section. You'll see *"Live Wallpaper" was blocked to protect your Mac*. Click **Open Anyway**.
   - Enter your Mac password or use Touch ID, then click **Open Anyway** once more.

   You only do this once. After that it opens like any other app.
6. **That's it.** A small picture icon appears at the top right of your screen, in the menu bar. The wallpapers download by themselves in the background (about 730 MB, a few minutes on most Wi-Fi), and the first one starts playing as soon as it arrives. Click **Open at Login** in the welcome message if you want it every time you turn on your Mac.

**If something looks wrong:**

- *I can't find the icon.* Open Live Wallpaper again from Applications. Its menu drops down from wherever the icon is. On a crowded menu bar the icon can sit behind the notch; quit another menu bar app to make room.
- *Nothing is playing yet.* The first wallpaper has to download first. Click the icon to see how far along it is. If the Wi-Fi drops or the Mac sleeps, it picks up again by itself within a few minutes.
- *The wallpaper is holding still.* It rests in Low Power Mode, while the screen is locked, and when full-screen apps cover the desktop.
- *One of my own videos doesn't show.* A video the Mac can't play is skipped and marked "can't be played" in the **Wallpapers** menu. `.mp4` and `.mov` files in H.264 or HEVC work.
- *There's a newer version.* The menu shows **Update Available** when there is one. Download it and drag it over the old app; your wallpapers stay.

**Uninstall:** click the menu bar icon → **Quit Live Wallpaper**, drag the app from Applications to the Trash, and delete the folder `~/Library/Application Support/Live Wallpaper` (in Finder: Go → Go to Folder…, paste that path).

<details>
<summary>Other ways to install (Homebrew, Terminal)</summary>

With Homebrew:

```bash
brew trust jeremiah123-luma/tap
brew install --cask jeremiah123-luma/tap/live-wallpaper
```

Or in Terminal, which skips the Open Anyway step because the download doesn't come through a browser:

```bash
curl -fsSL https://github.com/jeremiah123-luma/live-wallpaper/releases/latest/download/LiveWallpaper.zip -o /tmp/LiveWallpaper.zip && ditto -xk /tmp/LiveWallpaper.zip /Applications && open "/Applications/Live Wallpaper.app"
```

</details>

## Using it

Everything is in the menu bar icon:

- **Next Wallpaper** and **Pause**
- **Wallpapers**: pick the one you want now
- **Change Every**: 5 minutes, 15 minutes, 30 minutes, an hour, a day, or never
- **Open at Login**
- **Add Your Own Videos…** opens the folder; any `.mp4` or `.mov` you drop there joins the rotation
- **Art by Lukyan Art** and **Open This Wallpaper's Original Post**

It's easy on your Mac: it pauses when the screen is off or locked, when full-screen apps cover the desktop, and in Low Power Mode, and it never keeps the display awake.

## The art

Every wallpaper is by **[Lukyan Art](https://www.instagram.com/lukyan_illustrations/)** and is shared here with the artist's permission. Go follow them, and please ask the artist before reusing the art anywhere else.

| Polycarp in the arena | Constantinople from the icon room |
|---|---|
| ![Polycarp standing in the arena](preview/polycarp.gif) | ![An icon corner with a window onto Constantinople](preview/constantinople.gif) |
| [Original reel](https://www.instagram.com/reel/De9e--4BQkz/) by Lukyan Art | [Original reel](https://www.instagram.com/reel/DfpOHlOhFw5/) by Lukyan Art |

The eleven: Gethsemane, The Ascension, Polycarp in the Arena, Mount Athos, The Icon Room, The Empty Tomb, Christ in the Desert, Crossing the Red Sea, Didgori, The Lost Lamb, and The Three Wise Men.

## Why I built this

I kept saving pixel-art reels on Instagram, scenes like Gethsemane, an icon room, and the empty tomb, and I wanted them on my Mac instead of sitting in my saved folder. The Mac doesn't have a way to use a video as your wallpaper, so I built a small player that sits behind the desktop and rotates through them every 15 minutes. Once they were up on a big screen, the 720p downloads looked soft, so I added an upscaling step that redraws each frame at 4K. Then the newest clip turned out to have almost a second of black in the middle of it, and that is how the pipeline ended up checking every clip before it goes up.

## How it works

1. **Download.** `tools/add-reel.sh` pulls the reel with yt-dlp.
2. **Check.** `tools/check_clip.py` shrinks each frame to 160x90, then looks for black frames and compares the last frame with the first. If the jump at the loop point is more than twice the biggest normal frame-to-frame change, the loop will visibly pop.
3. **Fix.** If a clip fails, the checker keeps its longest stretch without black frames. It then fades the last second into the first second, so the final frame is the frame just before the loop point and the clip restarts without a jump.
4. **Upscale.** `tools/upscale.sh` splits the clip into frames and runs Real-ESRGAN's `realesr-animevideov3` model on each one: 4x for 720p sources, 2x for 1080p. It then encodes the result as 4K HEVC.
5. **Fit the screen (only for portrait reels).** A reel is tall and a Mac screen is wide. `--crop=W:H:X:Y` cuts a landscape window out of it. `--extend` keeps the whole reel in the middle and runs `tools/extend_sides.py`, which builds new sides out of patches of the reel's own sky and ground, lined up on the art's pixel grid and never copied from the figure. `--pixel` runs `tools/pixelate.sh` on ordinary footage: it shrinks it to a coarse grid and limits it to one 40-colour palette for the whole clip.
6. **Play.** `src/main.swift` (AppKit + AVFoundation) puts a borderless window at desktop level on every screen and loops the clip with `AVPlayerLooper`. As an app it downloads the finished clips listed in `catalog.json` from this repo's releases and checks each one's size and SHA-256 before it plays.

### Problems I ran into

- **Black frames in a downloaded reel.** The empty tomb reel goes black for 24 frames (0.8 s) in the middle, so the desktop went black every 20 seconds. That is why the checker exists.
- **Loops that jump.** Most reels aren't made to loop. My first fix used ffmpeg's `xfade`, but its last frame is still partly the old picture, so the loop still popped. The fix now builds the blend by hand with an alpha fade, which ends exactly on the frame before the loop point.
- **A black flash on every switch.** The player used to swap in the next clip before its first frame was decoded. Now the new clip goes on a second layer and fades in only once `isReadyForDisplay` is true.
- **Decoding 4K for nobody.** One night the player decoded about 785,000 frames but only about 37,000 reached the screen, because it kept going with the display off. It now pauses when the screen sleeps or locks, and starts again when you come back.
- **The upscaler crashed with no error.** Real-ESRGAN looks for its models relative to the current folder, so it segfaulted whenever the script ran from anywhere else. The script now passes `-m` with the full path.

## Tech stack

- **Swift** (AppKit, AVFoundation, Core Animation) for the player, built with `swiftc`, no Xcode project
- **Python** with NumPy for the clip checker, and OpenCV for growing the sides of a portrait reel
- **Bash** for the pipeline
- **ffmpeg** for frames, trimming, the loop blend, and HEVC encoding (VideoToolbox)
- **yt-dlp** for downloading
- **[Real-ESRGAN](https://github.com/xinntao/Real-ESRGAN)** (ncnn-vulkan build) for upscaling
- **launchd** / **SMAppService** to start the player at login

I built it with help from Claude Code.

## Build it yourself, or make your own clips

You don't need any of this to use the app. It's for building from source or turning your own reels into wallpapers.

```bash
xcode-select --install          # if swiftc is missing
git clone https://github.com/jeremiah123-luma/live-wallpaper.git ~/Wallpapers
cd ~/Wallpapers
tools/build-app.sh              # makes dist/Live Wallpaper.app
```

The clip pipeline needs Homebrew (`brew install ffmpeg yt-dlp`) and Python 3, and expects the repo at `~/Wallpapers`. `tools/setup.sh` downloads Real-ESRGAN, builds a bare player that reads `~/Wallpapers/clips-hd`, and starts it at login; `tools/get-clips.sh` rebuilds the eleven clips from the links in `clips.txt` (10 minutes to an hour each, mostly upscaling). To turn a reel of your own into a wallpaper:

```bash
tools/add-reel.sh "https://www.instagram.com/reel/..." my-clip
```

To check a clip without changing anything, run `python3 tools/check_clip.py clips-hd/1-my-clip.mp4`. To test rotation quickly, run the bare player with `LW_ROTATE=60`.

## Folder layout

| Path | What's there | In git |
|---|---|---|
| `src/main.swift` | the player (the app and the bare build) | yes |
| `catalog.json` | the clips the app downloads, with sizes and checksums | yes |
| `clips.txt` | links to the eleven original reels, with each one's options | yes |
| `tools/` | build-app, setup, get-clips, add-reel, upscale, the clip checker, extend_sides, and pixelate | yes |
| `assets/` | the app icon | yes |
| `preview/` | the two short previews shown above | yes |
| `clips-src/` | downloaded (and fixed) clips | no |
| `clips-hd/` | the 4K clips the player plays | no |
| `stills/` | one frame from each clip, for a normal desktop picture | no |
| `tools/resr/` | Real-ESRGAN, downloaded by setup | no |

## License

The code is MIT, see [LICENSE](LICENSE). The art is by Lukyan Art, shared with the artist's permission, and is not covered by the MIT license. Real-ESRGAN is BSD-3-Clause and is downloaded, not included.
