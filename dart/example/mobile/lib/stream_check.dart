import 'dart:io';
import 'dart:math';

import 'package:ytmusic/ytmusic.dart';

Future<String> checkVideo(String id) async {
  final client = YtMusic.anonymous();
  var summary = '';
  try {
    final timer = Stopwatch()..start();
    final audio = client.bestAudio(id);
    summary =
        'Resolved in ${timer.elapsedMilliseconds} ms · itag ${audio.itag}\n';
    final bytes = await checkRanges(
      audio,
      renew: (offset) {
        summary += 'HTTP 403 at byte $offset. Requested one renewal.\n';
        return client.renewedAudio(id, audio.itag, audio.fromClient);
      },
    );
    return '${summary}Verified $bytes bytes across consecutive ranges.';
  } on FormatException catch (error) {
    throw FormatException('$summary${error.message}');
  } catch (error) {
    throw FormatException('$summary${error.runtimeType}. Check native logs.');
  } finally {
    client.close();
  }
}

Future<int> checkRanges(
  AudioStreamInfo audio, {
  AudioStreamInfo Function(int offset)? renew,
}) async {
  const chunk = 1024 * 1024;
  final length = audio.contentLength;
  if (length == null || length <= chunk) {
    throw const FormatException('Choose a track larger than 1 MiB.');
  }
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final limit = min(2 * chunk, length);
    var start = 0;
    var requests = 0;
    while (start < limit) {
      if (++requests > 64) {
        throw const FormatException('Too many small ranges.');
      }
      final end = min(start + chunk, limit) - 1;
      final request = await client.getUrl(Uri.parse(audio.url));
      request.headers.set(HttpHeaders.userAgentHeader, audio.userAgent);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      if (response.statusCode == 403 && renew != null) {
        await response.listen(null).cancel();
        final fresh = renew(start);
        renew = null;
        if (fresh.itag != audio.itag ||
            fresh.mime != audio.mime ||
            fresh.codec != audio.codec ||
            fresh.contentLength != length ||
            fresh.url.isEmpty) {
          throw const FormatException('Renewed stream identity changed.');
        }
        audio = fresh;
        continue;
      }
      final range = response.headers.value(HttpHeaders.contentRangeHeader);
      if (response.statusCode != 206) {
        throw FormatException(
          'Range $start–$end failed (HTTP ${response.statusCode}).',
        );
      }
      final match = RegExp(
        r'^bytes (\d+)-(\d+)/(\d+)$',
        caseSensitive: false,
      ).firstMatch(range ?? '');
      final last = match == null ? null : int.tryParse(match[2]!);
      if (match == null ||
          last == null ||
          last < start ||
          last > end ||
          int.tryParse(match[1]!) != start ||
          int.tryParse(match[3]!) != length) {
        throw const FormatException('Inconsistent Content-Range.');
      }
      var count = 0;
      await for (final block in response.timeout(const Duration(seconds: 15))) {
        count += block.length;
      }
      if (count != last - start + 1) {
        throw const FormatException('Incomplete range.');
      }
      start += count;
    }
    return start;
  } finally {
    client.close(force: true);
  }
}
