import 'package:test/test.dart';
import 'package:ytmusic/ytmusic.dart';

void main() {
  test('version string is present', () {
    expect(YtMusic.version, startsWith('ytmusic-zig'));
  });

  test('anonymous client searches songs', () {
    final client = YtMusic.anonymous();
    addTearDown(client.close);
    final tracks = client.searchSongs('daft punk');
    expect(tracks, isNotEmpty);
    expect(tracks.first.title, isNotEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
