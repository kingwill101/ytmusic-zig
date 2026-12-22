/// YouTube Music client (InnerTube API) over the Zig ytmusic library.
///
/// Create a client with [YtMusic.anonymous] or [YtMusic.withCookies],
/// call search methods, and let the finalizer (or [YtMusic.close])
/// release the native handle.
library;

import 'dart:convert';
import 'dart:ffi' as ffi;

import 'package:ffi/ffi.dart' as pkgffi;

import 'ytmusic_ffi.dart' as native;

/// Thrown when a native call fails; [message] carries the Zig-side
/// last-error text when available.
class YtMusicException implements Exception {
  YtMusicException(this.message);

  final String message;

  @override
  String toString() => 'YtMusicException: $message';
}

/// A linked artist credit on a track/album.
class Artist {
  const Artist({required this.name, this.id, this.channel = false});

  final String name;
  final String? id;

  /// True when the credit links to a plain YouTube channel, not an
  /// artist page (covers, edits, reactions).
  final bool channel;

  factory Artist.fromJson(Map<String, dynamic> json) => Artist(
    name: json['name'] as String? ?? '',
    id: json['id'] as String?,
    channel: json['channel'] == true,
  );

  @override
  String toString() => name;
}

/// An album reference (on a track) or a full album (search result).
class Album {
  const Album({
    required this.title,
    this.id,
    this.browseId,
    this.playlistId,
    this.artists = const [],
    this.year,
    this.trackCount,
  });

  final String title;

  /// Playlist id when used as a track's album reference.
  final String? id;
  final String? browseId;
  final String? playlistId;
  final List<Artist> artists;
  final int? year;
  final int? trackCount;

  factory Album.fromTrackJson(Map<String, dynamic> json) =>
      Album(title: json['name'] as String? ?? '', id: json['id'] as String?);

  factory Album.fromJson(Map<String, dynamic> json) => Album(
    title: json['title'] as String? ?? '',
    browseId: json['browse_id'] as String?,
    playlistId: json['playlist_id'] as String?,
    artists: _artistsFromJson(json['artists']),
    year: (json['year'] as num?)?.toInt(),
    trackCount: (json['track_count'] as num?)?.toInt(),
  );

  @override
  String toString() => title;
}

/// A playlist search result.
class Playlist {
  const Playlist({
    required this.id,
    required this.title,
    this.author,
    this.owned = false,
    this.isPublic,
    this.trackCount,
  });

  final String id;
  final String title;
  final String? author;
  final bool owned;
  final bool? isPublic;
  final int? trackCount;

  factory Playlist.fromJson(Map<String, dynamic> json) => Playlist(
    id: json['id'] as String? ?? '',
    title: json['title'] as String? ?? '',
    author: json['author'] as String?,
    owned: json['owned'] == true,
    isPublic: json['public'] as bool?,
    trackCount: (json['track_count'] as num?)?.toInt(),
  );

  @override
  String toString() => title;
}

/// A song/video search result.
class Track {
  const Track({
    required this.title,
    this.videoId,
    this.artists = const [],
    this.album,
    this.durationMs,
    this.explicit = false,
    this.kind = 'song',
  });

  final String? videoId;
  final String title;
  final List<Artist> artists;
  final Album? album;

  /// Duration in milliseconds (the `duration` JSON key), when known.
  final int? durationMs;
  final bool explicit;

  /// `song` or `video`.
  final String kind;

  factory Track.fromJson(Map<String, dynamic> json) => Track(
    videoId: json['video_id'] as String?,
    title: json['title'] as String? ?? '',
    artists: _artistsFromJson(json['artists']),
    album: json['album'] is Map<String, dynamic>
        ? Album.fromTrackJson(json['album'] as Map<String, dynamic>)
        : null,
    durationMs: (json['duration'] as num?)?.toInt(),
    explicit: json['explicit'] == true,
    kind: json['kind'] as String? ?? 'song',
  );

  @override
  String toString() => title;
}

/// A resolved audio stream for a video (models.AudioFormat on the Zig
/// side). [url] is signature- and n-parameter-decoded by the native
/// library; play it with [userAgent] as the `User-Agent` header.
class AudioStreamInfo {
  const AudioStreamInfo({
    required this.itag,
    required this.url,
    required this.mime,
    required this.codec,
    required this.bitrate,
    this.durationMs,
    this.contentLength,
    this.loudnessDb,
    required this.fromClient,
    required this.userAgent,
  });

  final int itag;
  final String url;
  final String mime;
  final String codec;
  final int bitrate;
  final int? durationMs;
  final int? contentLength;
  final double? loudnessDb;

  /// Opaque, stable native client strategy. Pass it unchanged to
  /// [YtMusic.renewedAudio]; it is not YouTube's public client id.
  final int fromClient;
  final String userAgent;

  factory AudioStreamInfo.fromJson(Map<String, dynamic> json) =>
      AudioStreamInfo(
        itag: (json['itag'] as num?)?.toInt() ?? 0,
        url: json['url'] as String? ?? '',
        mime: json['mime'] as String? ?? '',
        codec: json['codec'] as String? ?? '',
        bitrate: (json['bitrate'] as num?)?.toInt() ?? 0,
        durationMs: (json['duration_ms'] as num?)?.toInt(),
        contentLength: (json['content_length'] as num?)?.toInt(),
        loudnessDb: (json['loudness_db'] as num?)?.toDouble(),
        fromClient: (json['from_client'] as num?)?.toInt() ?? 0,
        userAgent: json['user_agent'] as String? ?? '',
      );

  Map<String, Object?> toJson() => {
    'itag': itag,
    'from_client': fromClient,
    'url': url,
    'mime': mime,
    'codec': codec,
    'bitrate': bitrate,
    'duration_ms': durationMs,
    'content_length': contentLength,
    'loudness_db': loudnessDb,
    'user_agent': userAgent,
  };
}

List<Artist> _artistsFromJson(Object? value) {
  if (value is! List) return const [];
  return value
      .whereType<Map<String, dynamic>>()
      .map(Artist.fromJson)
      .toList(growable: false);
}

/// A YouTube Music client. All calls are synchronous and block the
/// calling isolate while the native library works.
class YtMusic implements ffi.Finalizable {
  YtMusic._(this._handle) {
    _finalizer.attach(this, _handle, detach: this);
  }

  final ffi.Pointer<ffi.Void> _handle;
  bool _closed = false;

  static final ffi.NativeFinalizer _finalizer = _createFinalizer();

  static ffi.NativeFinalizer _createFinalizer() {
    final ffi.Pointer<
      ffi.NativeFunction<ffi.Void Function(ffi.Pointer<ffi.Void>)>
    >
    ptr = ffi.Native.addressOf(native.ytm_destroy);
    return ffi.NativeFinalizer(ptr.cast());
  }

  /// The native library version string.
  static String get version =>
      native.ytm_version().cast<pkgffi.Utf8>().toDartString();

  /// Creates a signed-out client.
  factory YtMusic.anonymous() {
    final handle = native.ytm_anonymous_create();
    if (handle == ffi.nullptr) {
      throw YtMusicException('failed to create anonymous client');
    }
    return YtMusic._(handle);
  }

  /// Creates a signed-in client from a `Cookie` header value.
  factory YtMusic.withCookies(String cookies) {
    final ptr = cookies.toNativeUtf8();
    try {
      final handle = native.ytm_with_cookies_create(ptr.cast<ffi.Uint8>());
      if (handle == ffi.nullptr) {
        throw YtMusicException('failed to create client from cookies');
      }
      return YtMusic._(handle);
    } finally {
      pkgffi.calloc.free(ptr);
    }
  }

  /// The message behind the last failure on this client, if any.
  String get lastError {
    final ptr = native.ytm_last_error(_handle);
    try {
      return ptr.cast<pkgffi.Utf8>().toDartString();
    } finally {
      native.ytm_free_str(ptr);
    }
  }

  /// Searches songs matching [query].
  List<Track> searchSongs(String query) =>
      _search(query, native.ytm_search_songs, Track.fromJson);

  /// Searches albums matching [query].
  List<Album> searchAlbums(String query) =>
      _search(query, native.ytm_search_albums, Album.fromJson);

  /// Searches playlists matching [query].
  List<Playlist> searchPlaylists(String query) =>
      _search(query, native.ytm_search_playlists, Playlist.fromJson);

  /// Resolves the best audio stream for [videoId].
  ///
  /// Throws a [YtMusicException] carrying the native last-error text when
  /// no stream could be resolved.
  AudioStreamInfo bestAudio(String videoId) {
    _ensureOpen();
    final idPtr = videoId.toNativeUtf8();
    ffi.Pointer<ffi.Uint8> result;
    try {
      result = native.ytm_best_audio(_handle, idPtr.cast<ffi.Uint8>());
    } finally {
      pkgffi.calloc.free(idPtr);
    }
    if (result == ffi.nullptr) {
      final error = lastError;
      throw YtMusicException(
        error.isEmpty ? 'best audio resolution failed' : error,
      );
    }
    return _decodeAudio(result, 'unexpected best audio response shape');
  }

  /// Renews an expired audio URL using the same video, itag, and client
  /// strategy returned by [bestAudio]. The handle must remain open between
  /// resolution and renewal so cookies and client state are preserved.
  AudioStreamInfo renewedAudio(String videoId, int itag, int fromClient) {
    _ensureOpen();
    final idPtr = videoId.toNativeUtf8();
    ffi.Pointer<ffi.Uint8> result;
    try {
      result = native.ytm_renewed_audio(
        _handle,
        idPtr.cast<ffi.Uint8>(),
        itag,
        fromClient,
      );
    } finally {
      pkgffi.calloc.free(idPtr);
    }
    if (result == ffi.nullptr) {
      final error = lastError;
      throw YtMusicException(error.isEmpty ? 'audio renewal failed' : error);
    }
    return _decodeAudio(result, 'unexpected renewed audio response shape');
  }

  AudioStreamInfo _decodeAudio(
    ffi.Pointer<ffi.Uint8> result,
    String unexpectedShapeMessage,
  ) {
    try {
      final decoded = jsonDecode(result.cast<pkgffi.Utf8>().toDartString());
      if (decoded is! Map<String, dynamic>) {
        throw YtMusicException(unexpectedShapeMessage);
      }
      return AudioStreamInfo.fromJson(decoded);
    } finally {
      native.ytm_free_str(result);
    }
  }

  List<T> _search<T>(
    String query,
    ffi.Pointer<ffi.Uint8> Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint8>,
    )
    fn,
    T Function(Map<String, dynamic>) fromJson,
  ) {
    _ensureOpen();
    final queryPtr = query.toNativeUtf8();
    ffi.Pointer<ffi.Uint8> result;
    try {
      result = fn(_handle, queryPtr.cast<ffi.Uint8>());
    } finally {
      pkgffi.calloc.free(queryPtr);
    }
    if (result == ffi.nullptr) {
      final error = lastError;
      throw YtMusicException(error.isEmpty ? 'search failed' : error);
    }
    try {
      final decoded = jsonDecode(result.cast<pkgffi.Utf8>().toDartString());
      if (decoded is! List) {
        throw YtMusicException('unexpected search response shape');
      }
      return decoded
          .whereType<Map<String, dynamic>>()
          .map(fromJson)
          .toList(growable: false);
    } finally {
      native.ytm_free_str(result);
    }
  }

  /// Releases the native handle now instead of at GC time.
  void close() {
    if (_closed) return;
    _closed = true;
    _finalizer.detach(this);
    native.ytm_destroy(_handle);
  }

  void _ensureOpen() {
    if (_closed) throw StateError('YtMusic client is closed');
  }
}
