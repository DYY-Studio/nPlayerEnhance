# nPlayer iOS Enhance

> A small tribute to nPlayer, an exceptionally well-designed player that has served us reliably for years.

> [!Warning]
>
> **Vibe Coding Project**

Raises `nPlayer`'s subtitle refresh rate and exposes it as a settings item, and more.

No jailbreak. No inline hooks. Design for sideloading and non-JIT LiveContainer.

## What it does

### Subtitle Refresh Rate
- Hooks `-[CADisplayLink setFrameInterval:]` on nPlayer's subtitle render thread. nPlayer hard-codes `4` (≈15 Hz); when a rate is configured, the tweak substitutes the matching integer divisor of the display's maximum refresh rate.
- Injects a **Subtitle Refresh Rate** row at the top of nPlayer's Subtitle settings page. The row pushes a native single-choice list; each option stores its value under the `SubtitleRefreshRate` key in `NSUserDefaults`.

With no stored value the tweak leaves `frameInterval` at nPlayer's original value. The available options are the integer divisors of `UIScreen.mainScreen.maximumFramesPerSecond` (for example 15/30/60 on a 60 Hz device).

### Post Processing
- With `LibRendererPPHDRBridge` loaded and Post Processing enabled, the page exposes scaling, anti-aliasing, per-direction anti-ringing and **Debanding** controls.
- Debanding defaults to off. Enable it to smooth source color bands before scaling, using one iteration with threshold 3, radius 16 and no added grain. It works with the default scaling setting too.
- These processing settings apply to the next video. Debanding requires the matching Debanding-capable Bridge build.

### Live Settings Sync
- nPlayer's `-[MediaPlayerConfig setObject:forKey:]` writes values without KVO notifications, so the per-item config observer caches a snapshot and never refreshes while playing. The tweak wraps that setter and emits `willChange`/`didChange` for `ShowSubtitles`, `TextToSpeechEnabled`, `TextToSpeechSpeakingRate` and `TextToSpeechLanguage`, so toggling Show Subtitles or TTS during playback takes effect immediately.

### Subtitle Toggle Refresh
- Hiding subtitles clears the view but leaves nPlayer's internal "current cue is active" state untouched, so turning subtitles back on stayed blank until the next cue. The tweak marks the off→on transition and, right after the next render tick recomputes the current cue, re-pushes the active text and bitmap so the correct subtitle appears immediately.

### Decoder Switch Indicator
- Switching S/W → H/W during playback left the control bar's `H/W`/`S/W` label on the old value: nPlayer's H/W decoder factory posts `mediaPlayerDecoderChanged:` *before* installing the new decoder, and the producer re-reads the current decoder on the main queue, so it captures the outdated one and never notifies again. The tweak defers that notification until `[nPlayerView decoder]` reports H/W (16 ms steps, ~160 ms cap) and then lets the original re-read. S/W → H/W now updates once with no stale flash; the H/W → S/W path is untouched.

### Modern Format Support
- Hooks `+[FileBrowser itemTypeFromExtension:]` and `-[FileBrowser _enumerateForURL:usingBlock:completion:failure:]` to fix typos in nPlayer's built-in extension table (`lac3` → `ac3`, `dtsdh` → `dtshd`, missing `tiff`) and recognize additional modern audio, video, image, and text extensions across all protocols:
  - Audio: `ac3`, `dtshd`, `wv`, `tak`, `thd`, `truehd`, `mlp`, `caf`, `amr`, `awb`, `3ga`, `m4r`, `qoa`.
  - Video: `ivf`, `obu`, `av1`, `vvc`, `h266`, `266`, `h264`, `264`, `hevc`, `h265`, `265`, `m2v`, `mp2v`, `mp4v`, `divx`, `evo`, `nut`, `y4m`, `rmhd`.
  - Image: `tiff`, `apng`, `icns`, plus `webp` (iOS 14+), `avif` (iOS 16+), and `jxl` (iOS 17+).
  - Text / Source: `c`, `cpp`, `cc`, `h`, `hpp`, `hh`, `m`, `mm`, `java`, `php`, `mak`, `md`, `json`, `xml`, `yaml`, `yml`, `toml`, `ini`, `conf`, `log`, `py`, `js`, `ts`, `sh`, `svg`. `.txt` stays on its native subtitle type (`9`), and `asx` playlist mapping (`11`) applies only to `itemTypeFromExtension:`.

### Image Viewer Fixes
- Stops the `case 7` fallthrough in `-[FileBrowserBaseViewController openURL:]` so opening an image URL no longer invokes `viewDocumentWithPlayerItem:` after `viewImageWithPlaylist:`.
- Routes `.apng` and local animated `.webp` files (iOS 14+, detected from the first 32 bytes for a `VP8X` chunk with animation flag `0x02`) to `ImageWebView`. Static and remote `.webp` images stay on `ImageScrollView` with native zooming and no extra network reads.

### QuickTime Compatibility
- Appends `wav`, `caf`, `amr`, `ac3`, `ec3`, `eac3`, and `m4r` to `+[MediaPlayerConfig availableQuickTimeAudioFileExtensions]`.
- Extends `-[MediaPlayerController canUseQuickTimePlugin]` to also allow `hev1`, Dolby Vision (`dvh1`/`dvhe`), hardware-decoded `av01` (checked via `VTIsHardwareDecodeSupported`), and Apple spatial audio `apac` (iOS 18+), matching both big-endian (`QuickTimePlayerView`) and little-endian (`nPlayerView`) FourCC representations while preserving container, track, and hardware capability checks.

Recommend to use with `nPlayerModernBridge`, which brings modern ASS/SSA rendering to this great player.

## Requirements

- iOS 13.0+ (nPlayer 3.13.0 required)
- Injectable nPlayer iOS
- A hooking runtime providing `MSHookMessageEx` (Cydia Substrate, Substitute or ElleKit)
  - Jailbroken
  - TrollStore (TrollFools)
  - LiveContainer (has ElleKit already)
  - Sideloadly

## Development

Theos

## Build

```sh
make package
```

## License

MIT — see [LICENSE](LICENSE).
