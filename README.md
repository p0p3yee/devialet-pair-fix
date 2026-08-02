# devialet-pair-fix

Recovers a Devialet Phantom stereo pair that goes **completely silent the moment you pair it**.

Tested on 2× Phantom 95 dB, firmware 2.19.1.49152.

## The problem

Creating a stereo pair in the Devialet app does two things, two seconds apart:

1. forces **volume to 0** on both speakers, then
2. **drops the group's current source** entirely.

Neither is ever undone. The result is total silence on *every* input — optical,
Spotify Connect, AirPlay — not one channel, not one source. `GET /groups/current/sources/current`
returns `{}` and the volume endpoint answers `NoCurrentSource`.

## Why the app can't fix it

- **The app hits the same wall.** It reports "no audio source" and won't let you touch
  the volume slider, because there genuinely is no source. It has no more power here
  than the HTTP API does.
- **Splitting the pair does not restore sound** — and it's actively harmful. It throws
  away the state a restart needs to rebuild, which is why the obvious first move makes
  things worse.
- **Re-pairing, factory resets, and every network change are irrelevant.** This is not a
  Wi-Fi, DHCP, IGMP, band-steering or multicast problem.

The only thing that works is restarting **with the pair left intact**.

## The fix

1. Create the stereo pair in the app, as normal.
2. **Do not split it.**
3. Restart both speakers.
4. **Wait ~4 minutes** without touching anything.

Step 3 is just a restart — pulling power from both speakers for 10 seconds works
equally well. The scripts only save you walking to the speakers.

## Usage

```sh
./fix.sh                # bash   — macOS / Linux
./fix.py                # python — macOS / Linux, needs python3
.\fix.ps1               # PowerShell — Windows
```

Useful flags (same across all three):

```sh
./fix.sh --dry-run                              # diagnose only, change nothing
./fix.sh -y                                     # skip the confirmation prompt
./fix.sh --hosts 192.168.1.10,192.168.1.11      # skip discovery
```

PowerShell uses `-DryRun`, `-Yes`, `-SpeakerHosts`. If scripts are blocked:
`powershell -ExecutionPolicy Bypass -File .\fix.ps1`

## What the scripts do

All three implement the same six steps:

1. **Find the speakers.** mDNS (`_devialet-http._tcp`) on macOS/Linux; a local /24 scan
   on Windows, which can't browse mDNS service types.
2. **Diagnose.** Print serial, role, leader/follower, firmware, group state, and whether
   the fault signature (`current source: NONE`) is present.
3. **Restart both**, pair left intact, after confirming.
4. **Wait for them to return.** They must be seen *going down* first, then answer several
   consecutive checks — speakers keep serving for a few seconds after accepting a restart,
   so a naive "poll until reachable" returns instantly and lies.
5. **Wait out the audio lag** (~4 min, `--wait` to change).
6. **Re-diagnose** and print the rules for keeping it working.

## Things worth knowing

- **The API cannot tell you whether sound is audible.** `playingState: "playing"` means a
  stream is decoding, not that anything reaches the drivers. Use your ears.
- **Audio onset lags the restart by minutes**, and the two speakers start at different
  times — a window where only one channel plays is normal, not a channel fault.
- **Switching source re-breaks it.** Casting Spotify to a working pair drops it straight
  back to no-source. In its recovered state the pair tolerates only the source it
  auto-selected on boot.
- **A real stream is detectable**: `streamInfo` gains `bitDepth`/`channels`/`samplingRate`
  only when audio is genuinely decoding. `streamLock` and `codec` are not reliable —
  `streamLock` reads `true` off a lit-but-idle optical cable.
- **sourceIds are not stable.** They change across restarts and pairing. Never hardcode them.

## Requirements

Same network as the speakers. The API is plain HTTP on port 80, no auth, and needs
firmware 2.16.1+. Bash version needs `curl`; Python version needs `python3` (stdlib only);
PowerShell version needs 5.1+ with no modules.

## Status

This is a **workaround for a firmware defect**, not a repair. Expect to re-run it after
pairing, after switching source, and after any power interruption.
