import 'dart:async';
import 'dart:isolate';

import 'package:material_ui/material_ui.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart' as mpv;
import 'package:ytmusic/ytmusic.dart';

import 'stream_check.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  mpv.MpvAudioKit.ensureInitialized();
  runApp(const MaterialApp(home: ResolverCheck()));
}

Future<String> checkOffThread(String id) => Isolate.run(() => checkVideo(id));

Future<AudioStreamInfo> resolveOffThread(String id) =>
    Isolate.run(() => resolve(id));

AudioStreamInfo resolve(String id) {
  final client = YtMusic.anonymous();
  try {
    return client.bestAudio(id);
  } finally {
    client.close();
  }
}

class ResolverCheck extends StatefulWidget {
  const ResolverCheck({super.key});
  @override
  State<ResolverCheck> createState() => _ResolverCheckState();
}

class _ResolverCheckState extends State<ResolverCheck> {
  final input = TextEditingController(text: 'xyTlsLakoCU');
  String status = '';
  String? playbackError;
  bool busy = false;

  mpv.Player? player;
  final subscriptions = <StreamSubscription<dynamic>>[];
  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  double? drag;
  bool playing = false;
  bool buffering = false;
  bool loaded = false;

  mpv.Player createPlayer() {
    final p = mpv.Player();
    void listen<T>(Stream<T> stream, void Function(T value) update) {
      subscriptions.add(
        stream.listen((value) {
          if (mounted) setState(() => update(value));
        }),
      );
    }

    listen(p.stream.position, (value) => position = value);
    listen(p.stream.duration, (value) => duration = value);
    listen(p.stream.playing, (value) => playing = value);
    listen(p.stream.buffering, (value) => buffering = value);
    listen(
      p.stream.error,
      (_) => playbackError = 'Playback failed at ${clock(position)}.',
    );
    return p;
  }

  String clock(Duration time) =>
      '${time.inMinutes}:${(time.inSeconds % 60).toString().padLeft(2, '0')}';

  Future<void> command(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      if (mounted) {
        setState(
          () => status = 'Player command failed (${error.runtimeType}).',
        );
      }
    }
  }

  @override
  void dispose() {
    for (final sub in subscriptions) {
      unawaited(sub.cancel());
    }
    unawaited(player?.dispose());
    input.dispose();
    super.dispose();
  }

  Future<void> run({bool play = false}) async {
    final id = input.text.trim();
    if (!RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(id)) {
      setState(() => status = 'Enter an 11-character video ID.');
      return;
    }
    setState(() {
      busy = true;
      playbackError = null;
      status = 'Resolving with Zig…';
    });
    final timer = Stopwatch()..start();
    String summary = '';
    try {
      if (loaded) {
        await player!.stop();
        if (!mounted) return;
        setState(() {
          loaded = false;
          drag = null;
          duration = position = Duration.zero;
        });
      }
      if (!play) {
        setState(() => status = 'Resolving and checking audio ranges…');
        summary = await checkOffThread(id);
        return;
      }
      final audio = await resolveOffThread(id);
      if (!mounted) return;
      summary =
          'Resolved in ${timer.elapsedMilliseconds} ms · itag ${audio.itag}\n';
      final p = player ??= createPlayer();
      setState(() => status = '${summary}Opening stream…');
      // mpv's header list splits on commas in browser user agents.
      if (audio.userAgent.contains(RegExp(r'[\r\n\x00]'))) {
        throw const FormatException('Invalid user agent.');
      }
      await p.setRawProperty('user-agent', audio.userAgent);
      await p.open(mpv.Media(audio.url), play: true);
      if (!mounted) return;
      loaded = true;
    } on FormatException catch (error) {
      summary += error.message;
    } catch (error) {
      summary +=
          '${error.runtimeType} after ${timer.elapsedMilliseconds} ms. Check native logs.';
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          status = summary;
        });
      }
    }
  }

  double get maxMs =>
      duration.inMilliseconds > 0 ? duration.inMilliseconds.toDouble() : 1;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('YouTube Music · Zig')),
    body: ListView(
      padding: const EdgeInsets.all(20),
      children: [
        const Text('Anonymous native resolver. No fallback clients.'),
        const SizedBox(height: 20),
        TextField(
          controller: input,
          enabled: !busy,
          decoration: const InputDecoration(labelText: 'Video ID'),
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: busy ? null : () => run(play: true),
          icon: const Icon(Icons.play_arrow),
          label: const Text('Play stream'),
        ),
        OutlinedButton(
          onPressed: busy ? null : () => run(),
          child: const Text('Check stream'),
        ),
        const SizedBox(height: 16),
        if (busy) const LinearProgressIndicator(),
        Text(status),
        if (playbackError case final message?)
          Text(
            message,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        if (loaded && !busy) ...[
          if (buffering) const LinearProgressIndicator(),
          Slider(
            max: maxMs,
            value: (drag ?? position.inMilliseconds.toDouble()).clamp(
              0.0,
              maxMs,
            ),
            onChanged: duration.inMilliseconds > 0
                ? (v) => setState(() => drag = v)
                : null,
            onChangeEnd: (v) {
              setState(() => drag = null);
              command(() => player!.seek(Duration(milliseconds: v.round())));
            },
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                clock(
                  drag == null
                      ? position
                      : Duration(milliseconds: drag!.round()),
                ),
              ),
              IconButton.filled(
                tooltip: playing ? 'Pause' : 'Resume',
                icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                onPressed: () =>
                    command(() => playing ? player!.pause() : player!.play()),
              ),
              IconButton(
                tooltip: 'Stop',
                icon: const Icon(Icons.stop),
                onPressed: () => command(() async {
                  await player!.stop();
                  if (mounted) setState(() => loaded = false);
                }),
              ),
              Text(clock(duration)),
            ],
          ),
        ],
      ],
    ),
  );
}
