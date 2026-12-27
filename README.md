# MC-Jukebox

A CC:Tweaked music player for one computer, multiple monitors and a room full of speakers. Browse the library on one screen and control playback from another. The included 12-second track **First Light** lets you try the setup immediately.

[Studio HTML](docs/index.html) · [Song library](Songs) · [Live catalog](catalog.json) · [Catalog workflow](https://github.com/Nick76e/MC-Jukebox/actions/workflows/catalog.yml)

## Install in Minecraft

1. Use a CC:Tweaked computer with HTTP access to `raw.githubusercontent.com`. The player targets CC:Tweaked 1.105 or newer and uses the built-in `cc.audio.dfpwm` decoder.
2. Attach at least one speaker. Connect more speakers and monitors directly or through a wired modem network. Activate the modem on each remote peripheral. Give the jukebox exclusive control of its speakers while it plays.
3. Run each command separately at the CraftOS prompt.

```text
wget https://raw.githubusercontent.com/Nick76e/MC-Jukebox/main/updatejukebox.lua /updatejukebox.lua
/updatejukebox
/jukebox
```

Select **First Light** or press **Enter**. If you hear nothing, check the speaker count on screen and the Minecraft Jukebox/Note Blocks volume slider.

For future updates, press **Q**, run `/updatejukebox`, then run `/jukebox` again. At the root prompt, the shorter names `updatejukebox` and `jukebox` work too. The updater checks the download's version header, final marker, Lua syntax and staged file contents before replacing `/jukebox.lua`. It skips identical versions and keeps one previous version at `/jukebox.lua.bak`. It leaves unrelated files alone.

## Use the player

Each display adapts to its own dimensions, including 1×1 through 8×6 monitor walls. All screens share the active song, view, selection, transport and volume. Advanced monitors accept right-clicks. Normal monitors mirror the display and the computer keyboard remains usable. You can attach, detach and resize screens during playback.

| Action | On screen | Keyboard |
| --- | --- | --- |
| Browse | Mouse wheel or Up / Down page buttons | Up / Down or Page Up / Page Down |
| Play a track | Select its row | Enter |
| Return to the library while listening | Library or List | Backspace |
| Reopen the current track | Now playing or the current track strip | N |
| Pause or resume | Pause / Play | Space |
| Previous or next track | Prev / Next | Left / Right |
| Cycle Off → One → All → Off | Loop | L |
| Turn shuffle on or off | Shuffle | H |
| Seek | Tap the progress bar | |
| Adjust all speakers together | − / + | − / = |
| Resync all speakers | Sync on the track screen | R |
| Stop | Stop or X | S |
| Quit and restore the displays | | Q |

Each speaker receives the same mono stream. Volume starts at 100% and adjusts in 10% steps from 10% to 300%.

### Loop and shuffle

Use the row above the playback buttons in **Library** or **Now Playing**. A 1×1 monitor shows **Lp** and **Shuf**. Changes appear on every display immediately and leave the current song playing. Both settings start off when you launch the program.

- **Loop Off** plays through the library once, then stops. The default order is by title.
- **Loop One** repeats the current song, even with Shuffle on. Prev and Next still let you skip.
- **Loop All** starts over at the end. With Shuffle on, every pass gets a new order that avoids repeating the previous song at the boundary when there are at least two tracks.
- **Shuffle** plays each song once per pass. Turn it on during playback to keep the current song first. From idle, Play picks a random song. Selecting a row starts a new pass with that song. Prev and Next follow the shuffled order and wrap around within it. Refreshing the catalog preserves played tracks and mixes new songs into the remaining queue.

### Automatic speaker sync

The player decodes each audio block once and submits it to every connected speaker. It checks the named `speaker_audio_empty` events from the whole group before queuing the next block. Blocks are at most two seconds, with smaller blocks at file boundaries.

If acknowledgments arrive more than 150 ms apart, a speaker rejects a block, a response goes missing, or a speaker is connected or removed, the player regroups the speakers at the estimated playhead. With multiple speakers it also checks for a gap of over one second in controller events. This catches a server stall even if all the delayed events arrive together. A five-second cooldown limits repeated restarts during sustained lag. A resync can produce a short pause. Repeated speaker failures show a retry option.

CC:Tweaked reports when the speaker accepts more audio. It does not expose the exact point each Minecraft client is hearing. If you still hear an echo, press **R** or tap **Sync**. See the [speaker API](https://tweaked.cc/peripheral/speaker.html) and [monitor API](https://tweaked.cc/peripheral/monitor.html).

## Add your music with Studio

1. Open [docs/index.html](docs/index.html) on GitHub, use **Download raw file** and double-click the saved HTML file. Everything runs in your browser. No build, web server or account is needed for conversion.
2. Drop in MP3, WAV, or MP4 files, individually or in a mixed batch. Studio uses your browser's audio decoder. An MP4 needs a supported audio track. If it fails, try a PCM WAV. Allow enough memory for the largest decoded track.
3. Edit the title and author of each song. A filename like `Artist - Title.wav` fills both fields automatically.
4. Pick a quality setting and an optional size target. Studio selects the highest allowed rate that fits each song and tells you when a target is too small. Peak normalization is optional. Use the preview button to hear the converted audio.
5. Click **Export ZIP** and extract it. In the [repository root](https://github.com/Nick76e/MC-Jukebox), choose **Add file → Upload files**. Drag the extracted `Songs` folder into the upload area and commit to `main`. Check that paths start with `Songs/<song-id>/` and contain only one `Songs` level. For large batches, use a Git checkout.
6. Watch [Build song catalog](https://github.com/Nick76e/MC-Jukebox/actions/workflows/catalog.yml). Once the action publishes the list, running players pick it up on their next successful refresh. The player checks every five seconds and keeps its last valid list through temporary errors. GitHub processing and caching may add a delay.

**Conversion threads** defaults to **Auto**. Studio uses up to eight Web Workers to encode different songs at the same time. Auto estimates how many files to process together from your device and file sizes. Choose a limit from 1 to 8 to adjust the load. Fewer threads reduce memory use on long tracks. Changing the limit lets active tracks finish and keeps completed tracks intact.

Each song stays on one worker, and the ZIP follows queue order even when songs finish out of order. If the browser blocks workers, Studio automatically converts one song at a time.

**This repository is public.** Only commit tracks you have permission to share publicly. Original MP3, WAV, and MP4 files stay on your machine. Studio never uploads files for you.

| Studio quality | Encoded audio per minute | Three-minute song |
| --- | ---: | ---: |
| 48 kHz | 360 KB | 1.08 MB |
| 24 kHz | 180 KB | 540 KB |
| 16 kHz | 120 KB | 360 KB |
| 12 kHz | 90 KB | 270 KB |

Sizes use decimal KB and MB and exclude metadata and ZIP overhead. The player upsamples lower rates to 48 kHz before playback to preserve pitch and duration. Start at 48 kHz for music.

## Repository layout and maintenance

Each track has its own folder under `Songs/`. Studio creates a stable folder name from the title and author, with a suffix for duplicates within a batch. Reusing the same title and author in a later export targets the same folder. To replace a song cleanly, replace its entire folder. To remove one, delete its folder and commit the change.

- `metadata.json` contains format version 1, `title`, `author`, `duration` in seconds, `sampleRate`, unpadded mono `samples` and `parts`.
- `0001.dfpwm`, `0002.dfpwm` and later parts form a continuous DFPWM1a stream. Each part except the last is 768,000 bytes. The player prefetches the next part, caches up to three compressed parts in RAM and leaves the computer's disk free of song data.
- The GitHub Action validates folders, skips incomplete tracks with warnings and regenerates `catalog.json`. The catalog includes a revision for each song so replacing the audio invalidates cached data. Manual rebuilds are available from the workflow page. The workflow needs permission to commit the catalog on `main`.
- The display supports the CC character set. Characters the terminal cannot render may appear as question marks. The metadata retains the original text.

To rebuild or test from the repository root, run the following commands. The catalog needs only Python 3. The Lua tests run with Lua 5.3 or `texlua`. The browser tests need Python Playwright and Chromium. The smoke test also needs AAC support in Chromium and FFmpeg with DFPWM and MP3 encoding support. Set `STUDIO_BROWSER` to a Chromium executable if needed.

```sh
python3 tools/catalog.py
python3 -m unittest discover -s tests
lua tests/player.lua
lua tests/updater.lua
python3 tests/studio_smoke.py
python3 tests/studio_parallel.py
```

The player tests simulate a CraftOS computer, monitors, HTTP responses and independent speaker buffers. Supply a CC:Tweaked `dfpwm.lua` path as the first argument to `tests/player.lua` to use the reference decoder.
