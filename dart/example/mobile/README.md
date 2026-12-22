# Mobile playback check

Run from this directory with Flutter, Zig 0.16 and the Android NDK installed.

```
flutter pub get
flutter run -d <device-id>
```

Enter an 11-character YouTube video ID. Both actions resolve anonymously
using the local Zig package on a worker isolate. Neither uses a fallback.

- **Play stream** opens the URL in mpv with the resolver's user agent.
  Pause, resume, seek or stop from the player controls.
- **Check stream** stops playback and checks up to 2 MiB using Dart HTTP.
  Each request asks for at most 1 MiB. The check accepts shorter contiguous
  ranges and verifies status, Content-Range and byte count. Use a track
  larger than 1 MiB. The example does not save audio.

For native transport and solver errors, run
`adb logcat -s ytmusic-zig:W`. Rebuild after Zig changes. Hot reload
only replaces Dart code.

If a range returns HTTP 403, the check reports the offset and requests one
renewal on the open Zig client. It retries at that byte only if the format
and length still match. A second refusal ends the check.
