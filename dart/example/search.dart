import 'dart:io';

import 'package:ytmusic/ytmusic.dart';

import 'mobile/lib/stream_check.dart';

Future<void> main(List<String> args) async {
  final check = args.isNotEmpty && args.first == '--check';
  if (args.contains('--help') ||
      (check &&
          (args.length != 2 ||
              !RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(args.last)))) {
    print(
      'dart run example/search.dart [search terms]\n'
      'dart run example/search.dart --check VIDEO_ID',
    );
    if (!args.contains('--help')) exitCode = 64;
    return;
  }
  if (check) {
    try {
      print(await checkVideo(args.last));
    } on FormatException catch (error) {
      stderr.writeln(error.message);
      exitCode = 1;
    }
    return;
  }
  final client = YtMusic.anonymous();
  try {
    final query = args.isEmpty ? 'daft punk' : args.join(' ');
    print('ytmusic ${YtMusic.version} — searching for "$query"');
    final tracks = client.searchSongs(query);
    print('${tracks.length} result(s):');
    for (final track in tracks.take(10)) {
      final artists = track.artists.map((a) => a.name).join(', ');
      print('  ${track.videoId ?? "unavailable"}  ${track.title} — $artists');
    }
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exitCode = 1;
  } catch (error) {
    stderr.writeln('Request failed (${error.runtimeType}). Check native logs.');
    exitCode = 1;
  } finally {
    client.close();
  }
}
