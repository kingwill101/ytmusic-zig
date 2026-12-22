# YouTube Music examples

From the Dart package directory, search for a track and check its video ID.

```
dart pub get
dart run example/search.dart daft punk
dart run example/search.dart --check xyTlsLakoCU
```

The check uses the anonymous Zig resolver, reports resolution time and format,
then verifies up to 2 MiB across consecutive byte ranges without printing the signed URL.
For the same check on a phone, see the [Flutter example](mobile/README.md).

If a range returns HTTP 403, the check reports the offset and requests one
renewal on the open Zig client. It retries at that byte only if the format
and length still match. A second refusal ends the check.
