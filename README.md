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

Lyrion installs the plugins straight from this repository and keeps them up to date.

1. Open Lyrion's web interface and go to *Settings > Manage Plugins*. If a page called
   *Before you change plugin settings* appears, tick *I understand the risks and agree*
   and click *Apply*.

2. Scroll down to *Additional Repositories*, paste this address into the empty box, and
   click *Apply*:

   ```
   https://raw.githubusercontent.com/jmbezekiel/lyrion-plugins/main/repo/repo.xml
   ```

   Use exactly this address. The address of the GitHub page does not work.

3. The page now has a section called *jmbezekiel's plugins*. Tick **SmoothMix** and
   **Spaced Shuffle** there, click *Apply*, and confirm with *OK*.

4. Restart Lyrion, either when it offers to or with

       sudo systemctl restart lyrionmusicserver

5. Turn SmoothMix on for your player: *Settings > Player*, choose the player, choose
   *SmoothMix* from the list of pages, set *SmoothMix* to *Yes* and click *Apply*.
   Spaced Shuffle needs no setup: just press the shuffle button.

If the section in step 3 does not appear, check the address for typing errors and that
the server can reach the internet.

**Updates.** Lyrion checks once a day. With *Update plugins automatically* ticked on the
*Manage Plugins* page it downloads new versions by itself and uses them after the next
restart. Otherwise it tells you that there is an update.

*Use unsupported extensions* on the same page is something else (a list kept by the Lyrion
community) and is not needed.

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

**Press Lyrion's normal shuffle button**, in the web interface, on the remote or on the
player. Every press gives a new order with songs from the same album kept apart. The
current song keeps playing and moves to the top. Playlists loaded while shuffle is on are
shuffled the same way.

In the web interface the button also works while the player is off. The remote's button does
not, because Lyrion ignores most remote buttons then. If the web button does nothing right
after installing or updating the plugin, reload the page with Ctrl+Shift+R (Cmd+Shift+R on
a Mac), since browsers keep Lyrion's old scripts for up to a week.

To turn shuffle off and get the original order back, use *Turn shuffle off* in the plugin's
menu.

**The menu** is called *Spaced Shuffle* and is under *My Apps*: on the left side of the home
page in Lyrion's web interface (click *My Apps* to open the list), or in the home menu of the
player. It is also at `http://<your server>:9000/plugins/spacedshufflemenu/index.html`.

- **Mix playlists**: tick the playlists to use, then **Play the selected playlists**.
  Songs that are in more than one are played once.
- **Shuffle the current queue**: the same as pressing the shuffle button.
- **Turn shuffle off**: shown while shuffle is on.

**Settings** are under *Settings > Advanced > Spaced Shuffle*:

| Setting | Default | |
| --- | --- | --- |
| Use for the shuffle button | Yes | *No* gives Lyrion's shuffle button its normal behaviour back |
| Songs between the same album | 20 | 0 to 500. An album with too many songs for that is spread out as evenly as possible |

From the command line interface or a home automation system:

    <player> spacedshuffle queue
    <player> spacedshuffle mix playlists:<id>,<id>
    <player> playlist shuffle 0

## Development

    prove t/            # run the tests
    python3 build.py    # package both plugins into repo/

To release a change, raise the version in the plugin's `install.xml`, run `build.py`, then
commit and push everything including `repo/`. Lyrion only offers an update when the version
goes up. GitHub can take a few minutes to serve the new files.

`SmoothMix/helper.pl` does the audio work, one process per track. `SmoothMix/Plugin.pm`
decides what each process should do. `SpacedShuffle/Shuffle.pm` is the ordering.
