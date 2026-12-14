import 'package:ytmusic/ytmusic.dart';

void main(List<String> args) {
  final query = args.isEmpty ? 'daft punk' : args.join(' ');
  final client = YtMusic.anonymous();
  try {
    print('ytmusic ${YtMusic.version} — searching for "$query"');
    final tracks = client.searchSongs(query);
    print('${tracks.length} result(s):');
    for (final track in tracks.take(10)) {
      final artists = track.artists.map((a) => a.name).join(', ');
      print('  ${track.title} — $artists');
    }
  } finally {
    client.close();
  }
}
