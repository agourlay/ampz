# ampz

<p align="center">
  <img src="src/assets/playhead.svg" width="224" height="224" alt="Playhead, the ampz logo: a peach A with a play button cutout">
</p>

<p align="center">
  <a href="https://github.com/agourlay/ampz/actions/workflows/ci.yml"><img src="https://github.com/agourlay/ampz/actions/workflows/ci.yml/badge.svg" alt="CI status"></a>
  <a href="https://github.com/agourlay/ampz/releases"><img src="https://img.shields.io/badge/releases-Linux-377A68" alt="Linux releases"></a>
  <a href="#build-from-source"><img src="https://img.shields.io/badge/Zig-0.17.1-F7A41D" alt="Zig 0.17.1"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-blue" alt="License: Apache-2.0"></a>
  <img src="https://img.shields.io/badge/%E2%9C%A8-AI%20generated-7057a3" alt="AI generated">
</p>

ampz is a Linux MP3, WAV, and FLAC player written from scratch in Zig with zero third-party dependencies. It scans a music folder and its subfolders, lets you browse by artist and album, and plays the filtered tracks in order.

## Download and play

Download the Linux binary matching `uname -m` (`x86_64` or `aarch64`) from [GitHub Releases](https://github.com/agourlay/ampz/releases). You’ll need X11 or XWayland and either PulseAudio or PipeWire’s PulseAudio service.

From the download directory, make the player executable and start it with your music folder.

```sh
mv "ampz-$(uname -m)-linux" ampz
chmod +x ampz
./ampz "$HOME/Music"
```

![ampz showing the search bar, artist and album filters, track list, and playback controls](ampz.png)

## Library and controls

ampz reads ID3v1 and ID3v2 tags from MP3 files and Vorbis comments from native FLAC files. For WAV files and untagged tracks, it takes the artist, album, and title from the folder and file names, such as `Artist/Album/Title.wav`. Each artist credited separately in ID3v2.4 or FLAC tags is searchable. Track names support Japanese text, precomposed Korean Hangul syllables, and color emoji.

Search narrows the current artist and album selection as you type. Words can match different fields in any order. For example, `quartet live` can match “City Quartet” in the artist field and “Live Sessions” in the album field. Search also covers titles and relative paths. ASCII letters match regardless of case.

The current file’s format and bitrate appear below the progress bar, opposite the playback clock. MP3 and FLAC show the average across encoded audio frames in kbps. WAV shows the stored PCM bitrate.

| Action | Control |
| --- | --- |
| Search | Ctrl+F or / |
| Paste into search | Ctrl+V |
| Leave search | Down or Tab to browse results, Escape to clear |
| Move focus between artists, albums, and tracks | Tab or Shift+Tab |
| Browse rows in the focused pane | Up, Down, Page Up, Page Down |
| Apply the highlighted artist or album and move to the next pane | Enter |
| Play the highlighted track | Enter in the tracks pane, or double-click a track |
| Pause or resume | Space |
| Previous or next track | Transport arrows |
| Seek | Click the progress bar or press Left or Right to skip five seconds |
| Quit | Q or Escape outside search |

Native FLAC playback supports 16-bit and 24-bit mono and stereo recordings, including fixed and variable block sizes. Files with an explicit speaker mask must assign a speaker to each channel. The decoder checks frame checksums and keeps the compressed audio and one decoded block in memory. The first seek into a new part of a track indexes the intervening frames.

WAV playback supports 16-bit and 24-bit little-endian PCM in mono or stereo, including extensible headers with 24 valid bits in a 32-bit container. For 24-bit WAV and FLAC, ampz sends 32-bit floating-point PCM to PulseAudio. At full volume, this preserves every source sample exactly.

The MP3 decoder supports mono and stereo MPEG-1, MPEG-2, and MPEG-2.5 Layer III at indexed constant or variable bitrates. Free-format MP3s are unsupported.

## Configuration

Save your preferred folder once, then start ampz without an argument.

```sh
./ampz --set-music-dir "$HOME/Music"
./ampz
```

ampz stores `music_folder` in `$XDG_CONFIG_HOME/ampz/config.json`. If `XDG_CONFIG_HOME` is empty, unset, or relative, it uses `~/.config/ampz/config.json`. Relative paths in the JSON resolve from the config file’s directory. A command-line folder takes precedence over `AMPZ_MUSIC_DIR`, which takes precedence over the saved folder. [Example config](config.json)

## Build from source

Zig 0.17.1 builds ampz offline with zero third-party dependencies. The executable is written to `zig-out/bin/ampz`.

```sh
zig build
zig build test
```

## Fuzzing

`zig build test` runs the seed corpus and PCM regression checks offline. To run a bounded, coverage-guided campaign locally, choose a target and an iteration budget.

| Target | What it checks |
| --- | --- |
| `flac` | Scans Vorbis comments, checks title, artists, and track number, and searches the scanned metadata using both spellings of voiced Japanese kana. Seeks forward and backward in fixed- and variable-block recordings and checks the end boundary. Regression tests compare the mono and stereo reference clips with their source PCM, including after seeks. |
| `wav` | Opens ordinary and extensible 16-bit and 24-bit PCM files, including mono, stereo, explicit speaker assignments, and odd-sized metadata chunks. Compares full and out-of-order reads with known samples and checks errors at frame boundaries. Regression cases check the specific errors for short format headers, inconsistent PCM fields, and malformed chunks. |
| `mp3-decoder` | Starts from six MP3 fixtures, checks that the frame scanner advances within the input, and decodes up to 16 consecutive frames with the same decoder to exercise the bit reservoir. |
| `mp3-file` | Checks titles encoded in Latin-1, UTF-8, and both UTF-16 byte orders, and reads title and artist fields from unsynchronised ID3v2.2, v2.3, and v2.4 tags. Verifies that stripping stacked APE and ID3 tags recovers the original audio, checks frame offsets and trimmed duration, and compares decoding after a seek with sequential decoding and saved FFmpeg PCM. |

```sh
bash scripts/fuzz.sh flac 10000
bash scripts/fuzz.sh wav 10000
bash scripts/fuzz.sh mp3-decoder 10000
bash scripts/fuzz.sh mp3-file 10000
```

CI runs the unit tests and a short fuzz smoke test on pushes and pull requests. Run `zig build test --fuzz=1000` locally to reproduce it. Pull requests also run a separate 10,000-iteration campaign per target. A newer run on the same pull request cancels the previous campaign.

The runner defaults to 10,000 iterations and a 15-minute timeout per target. Set `FUZZ_TIMEOUT` to change the timeout. Each input is limited to 16 KiB. Reports are written to `.zig-cache/fuzz-reports/<target>.log`. The ordinary test suite also compares every trimmed sample of the two MP3 reference clips with FFmpeg output, allowing a difference of one signed 16-bit PCM unit, and checks allocation cleanup during MP3 loading.

The reference files were verified with FFmpeg 8.0.1. From the repository root, this command regenerates the mono reference. Substitute `stereo` in both paths for the stereo clip.

```sh
ffmpeg -v error -i src/fixtures/mono.mp3 -f s16le - > src/fixtures/mono.s16le
```

To replay a saved input once, use the exact test name from its report and the input path printed by Zig. This example selects the WAV reader.

```sh
zig build test -Dtest-filter='fuzz WAV reader' -Dfuzz-replay=.zig-cache/f/crash
```

## Credits

Thanks to [Quod Libet](https://quodlibet.readthedocs.io/) for the browser design, [Zig](https://ziglang.org/) for the toolchain, and [X.Org](https://www.x.org/), [PulseAudio](https://www.freedesktop.org/wiki/Software/PulseAudio/), and [PipeWire](https://pipewire.org/) for the desktop and audio services.

We used [LAME](https://lame.sourceforge.io/) to generate test tones and [FFmpeg](https://ffmpeg.org/) to check the decoded samples. [minimp3](https://github.com/lieff/minimp3) helped with intensity stereo, and [Mutagen](https://mutagen.readthedocs.io/) with tag verification. Decoder references include the [FLAC specification](https://www.rfc-editor.org/rfc/rfc9639.html), the [MPEG audio specification](https://csclub.uwaterloo.ca/~pbarfuss/ISO11172-3.pdf), LAME’s [Huffman codes](https://github.com/lameproject/lame/blob/master/libmp3lame/tables.c) and [scalefactor bands](https://github.com/lameproject/lame/blob/master/libmp3lame/quantize_pvt.c), and FFmpeg’s [synthesis coefficients](https://github.com/FFmpeg/FFmpeg/blob/master/libavcodec/mpegaudiodsp_data.c).

[Noto Sans CJK JP](https://github.com/notofonts/noto-cjk) and [Noto Color Emoji](https://github.com/googlefonts/noto-emoji) supply the glyphs. The Unicode Consortium supplies the emoji sequences.

## License

Run `./ampz --license` to read the licenses included in the binary. ampz’s original code uses the [Apache License 2.0](LICENSE). The fonts and Unicode data have separate [third-party notices](src/fonts/LICENSE.txt).
