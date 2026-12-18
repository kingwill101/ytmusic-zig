import 'package:test/test.dart';
import 'package:ytmusic/ytmusic.dart';

void main() {
  test('version string is present', () {
    expect(YtMusic.version, startsWith('ytmusic-zig'));
  });

  test('audio response keeps the native renewal client id', () {
    final info = AudioStreamInfo.fromJson({
      'itag': 140,
      'from_client': 5,
      'url': 'https://example.com/audio',
      'mime': 'audio/mp4',
      'codec': 'mp4a.40.2',
      'bitrate': 128000,
      'content_length': 3200000,
      'user_agent': 'test-agent',
    });

    expect(info.fromClient, 5);
    expect(info.toJson()['from_client'], 5);
  });

  test('renewal rejects an unknown native client id', () {
    final client = YtMusic.anonymous();
    addTearDown(client.close);

    expect(
      () => client.renewedAudio('aAkMkVFwAoo', 140, 999),
      throwsA(
        isA<YtMusicException>().having(
          (error) => error.message,
          'message',
          contains('unknown renewal client id'),
        ),
      ),
    );
  });

  test('best audio resolves a playable stream', () {
    final client = YtMusic.anonymous();
    addTearDown(client.close);
    final info = client.bestAudio('aAkMkVFwAoo');
    expect(info.url, startsWith('https://'));
    expect(info.mime, startsWith('audio/'));
    expect(info.contentLength ?? 0, greaterThan(0));
    expect(info.fromClient, inInclusiveRange(1, 7));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('anonymous client searches songs', () {
    final client = YtMusic.anonymous();
    addTearDown(client.close);
    final tracks = client.searchSongs('daft punk');
    expect(tracks, isNotEmpty);
    expect(tracks.first.title, isNotEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
