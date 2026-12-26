# Lyrion plugins

Two independent plugins for [Lyrion Music Server](https://lyrion.org) 9.0 or later.
Install either one or both.

| Plugin | What it does |
| --- | --- |
| **SmoothMix** | Sends a player everything as 48 kHz, 24 bit FLAC, and levels, trims and crossfades tracks as they play |
| **SpacedShuffle** | Shuffles playlists or the queue so that songs from the same album stay well apart |

SmoothMix was made for a Squeezebox Boom that locks up when the sample rate or bit
depth changes between tracks. With it the player only ever sees one format. Nothing
is rendered in advance.

## Install

Lyrion can install the plugins from this repository and keep them up to date.

1. In Lyrion's web interface, open *Settings > Manage Plugins*. Lyrion may first ask you
   to accept the risks of third-party plugins.
2. Under *Additional Repositories*, paste this address into the empty field and click
   *Apply*:

       https://raw.githubusercontent.com/jmbezekiel/lyrion-plugins/main/repo/repo.xml

   It has to be this address. The address of the GitHub page itself does not work.
3. **SmoothMix** and **Spaced Shuffle** are now listed under *jmbezekiel's plugins*. Tick
   the ones you want and click *Apply*.
4. Restart Lyrion when it asks for it.

*Use unsupported extensions* on the same page is something else (a list kept by the Lyrion
community) and is not needed.

**Updates.** Lyrion checks once a day. With *Update plugins automatically* ticked it
downloads new versions by itself and uses them after the next restart. Otherwise it tells
you that there is an update.

**If you copied the plugins by hand before**, remove those copies first. Lyrion does not
install or update a plugin that it also finds there:

    sudo rm -r /usr/share/squeezeboxserver/Plugins/SmoothMix /usr/share/squeezeboxserver/Plugins/SpacedShuffle
    sudo systemctl restart lyrionmusicserver

Settings are kept.

Linux and macOS only. Everything else SmoothMix needs comes with Lyrion.

## SmoothMix

Off by default. Turn it on per player under *Settings > Player > SmoothMix*. Other
players are not affected. Changes apply from the next track.

| Setting | Default | |
| --- | --- | --- |
| SmoothMix | No | Fixed 48 kHz, 24 bit output, and everything below |
| Crossfade | On the server | *On the server*, *In the player* or *Off* |
| Crossfade length | 5 s | 1 to 15 s, shorter for very short tracks |
| Volume leveling | Yes | Plays every track at the same loudness |
| Loudness | -18 LUFS | Quiet tracks are raised by at most 12 dB, and never above -1 dBFS |
| Trim silence | Yes | At the start and end of tracks only |

**Crossfade.** Tracks from different albums are crossfaded. Consecutive tracks from
the same album play without a gap. *On the server* the fade is part of the audio and
the player just plays one track after the other. *In the player* the fade is left to
the player; this sets its own crossfade length.

**Leveling.** Each track is measured once, in the background, up to five tracks ahead,
and the result is kept in Lyrion's cache folder. While leveling is on, Lyrion's volume
adjustment (ReplayGain) is not applied to these tracks.

Limits:

- A server-side fade is decided when the server finishes sending a track, and players
  buffer ahead. If the next track is changed after that, the new one is still faded in
  if possible. Skipping to a track by hand is a plain cut. If the queue is cut short so
  that nothing follows, the last few seconds, which were held back for the fade, are lost.
- During a server-side fade the player already shows the next track.
- Leveling is per track, so an album whose tracks run into each other can change volume
  slightly at the track boundary.
- Tracks of a single file with a cue sheet are joined and faded, but not leveled or
  trimmed.
- Internet radio and streaming services only get the fixed format, and only for MP3,
  AAC, Ogg, Opus and FLAC streams. WMA, DSD and APE files are played by Lyrion as usual,
  without the fixed format.
- Players with a bitrate limit are left alone.

SmoothMix wraps three of Lyrion's internal functions, because there is no official way
for a plugin to choose how a local file is converted. A future Lyrion version could
change them. It was tested with 9.2.0.

## SpacedShuffle

Open *My Apps > Spaced Shuffle*, on the player or in the web interface:

- **Mix playlists**: tick the playlists to use, then **Play the selected playlists**.
  Songs that are in more than one are played once.
- **Shuffle the current queue**: reorders the queue without interrupting the current song.
- **Songs between the same album**: 20 by default. Any number from 0 to 500 can be set
  under *Settings > Advanced > Spaced Shuffle*. An album with too many songs for that
  is spread out as evenly as possible.

From the command line interface or a home automation system:

    <player> spacedshuffle queue
    <player> spacedshuffle mix playlists:<id>,<id>

Lyrion's own shuffle is turned off for the player, since it would undo the order.

## Development

    prove t/            # run the tests
    python3 build.py    # package both plugins into repo/

To release a change, raise the version in the plugin's `install.xml`, run `build.py`, then
commit and push everything including `repo/`. Lyrion only offers an update when the version
goes up. GitHub can take a few minutes to serve the new files.

`SmoothMix/helper.pl` does the audio work, one process per track. `SmoothMix/Plugin.pm`
decides what each process should do. `SpacedShuffle/Shuffle.pm` is the ordering.
