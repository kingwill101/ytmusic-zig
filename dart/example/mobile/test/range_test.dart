import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/stream_check.dart';
import 'package:ytmusic/ytmusic.dart';

void main() {
  for (final mode in ['pass', 'refuse', 'renew', 'persistent', 'changed']) {
    test('checks the second range ($mode)', () async {
      const chunk = 1024 * 1024;
      const length = chunk + 50;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <String?>[];
      server.listen((request) async {
        requests.add(request.headers.value(HttpHeaders.rangeHeader));
        if (requests.length == 3) {
          expect(request.uri.path, '/fresh');
          expect(request.headers.value('user-agent'), 'fresh');
        }
        final start = requests.length == 1 ? 0 : chunk;
        final end = start == 0 ? chunk - 1 : length - 1;
        final response = request.response;
        if (start > 0 &&
            mode != 'pass' &&
            (requests.length == 2 || mode == 'persistent')) {
          response.statusCode = 403;
        } else {
          response.statusCode = 206;
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/$length',
          );
          response.add(List.filled(end - start + 1, 0));
        }
        await response.close();
      });
      final audio = AudioStreamInfo(
        itag: 140,
        fromClient: 6,
        url: 'http://127.0.0.1:${server.port}/',
        mime: 'audio/mp4',
        codec: 'aac',
        bitrate: 128000,
        userAgent: 'test',
        contentLength: length,
      );
      final retry = !['pass', 'refuse'].contains(mode);
      var renewals = 0;
      await expectLater(
        checkRanges(
          audio,
          renew: !retry
              ? null
              : (offset) {
                  renewals++;
                  expect(offset, chunk);
                  return AudioStreamInfo(
                    itag: 140,
                    fromClient: 7,
                    url: '${audio.url}fresh',
                    mime: audio.mime,
                    codec: audio.codec,
                    bitrate: 128000,
                    userAgent: 'fresh',
                    contentLength: mode == 'changed' ? length + 1 : length,
                  );
                },
        ),
        ['pass', 'renew'].contains(mode)
            ? completion(length)
            : throwsFormatException,
      );
      expect(renewals, retry ? 1 : 0);
      expect(requests, [
        'bytes=0-1048575',
        'bytes=1048576-1048625',
        if (mode == 'renew' || mode == 'persistent') 'bytes=1048576-1048625',
      ]);
    });
  }

  for (final gap in [false, true]) {
    test('accepts clamped ranges but rejects gaps (gap: $gap)', () async {
      const block = 512 * 1024;
      const length = 3 * block;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var next = 0;
      server.listen((request) async {
        expect(request.headers.value('range'), startsWith('bytes=$next-'));
        final start = next + (gap && next > 0 ? 1 : 0);
        next += block;
        request.response
          ..statusCode = 206
          ..headers.set('content-range', 'bytes $start-${next - 1}/$length')
          ..add(List.filled(next - start, 0));
        await request.response.close();
      });
      final audio = AudioStreamInfo(
        itag: 140,
        fromClient: 6,
        url: 'http://127.0.0.1:${server.port}/',
        mime: 'audio/mp4',
        codec: 'aac',
        bitrate: 128000,
        userAgent: 'test',
        contentLength: length,
      );
      await expectLater(
        checkRanges(audio),
        gap ? throwsFormatException : completion(length),
      );
    });
  }
}
