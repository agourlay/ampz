# <img src="src/assets/playhead.svg" width="32" height="32" alt=""> ampz

ampz is a Linux music player for local MP3, WAV, and FLAC files. It scans your music folder and its subfolders so you can browse by artist or album and play the tracks in order.

![ampz playing On the Night Train, with Platform Lights selected in the track list](ampz.png)

## Download and play

Download the binary matching `uname -m` (`x86_64` or `aarch64`) from [GitHub Releases](https://github.com/agourlay/ampz/releases). You’ll need X11 or XWayland and either PulseAudio or PipeWire’s PulseAudio service.

Run these commands from the download directory.

```sh
mv "ampz-$(uname -m)-linux" ampz
chmod +x ampz
./ampz "$HOME/Music"
```

To remember your folder, run `./ampz --set-music-dir "$HOME/Music"` once. After that, start the player with `./ampz`.

## Controls

| Action | Control |
| --- | --- |
| Search within the current artist and album selection | Ctrl+F or / to search, Esc to clear |
| Browse artists, albums, and tracks | Tab between panes, Up/Down to browse, Enter to select |
| Play a track | Double-click it or press Enter in the track list |
| Pause or resume | Space |
| Seek | Drag the progress bar or press Left/Right to skip five seconds |
| Quit | Q outside search |

## Build from source

With Zig 0.17.1, run `zig build`. The player is written to `zig-out/bin/ampz`.

## License

[Apache License 2.0](LICENSE) · [Third-party notices](src/fonts/LICENSE.txt)
