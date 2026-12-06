import 'package:flutter/foundation.dart';

import 'torrent_file_ask.dart';

export 'torrent_file_pick.dart' show EpisodeNotInTorrent;

/// Minimal stub for [Torrents.stats] return type when torrents are removed.
class TorrentInfo {
  const TorrentInfo({
    this.downloadSpeed = 0,
    this.activePeers = 0,
    this.fileStats = const [],
  });

  final double downloadSpeed;
  final int activePeers;
  final List<Object> fileStats;
}

/// Torrents are permanently disabled in this build (torrserver_flutter removed).
class Torrents {
  static bool get allowed => false;
  static bool get supported => false;

  static Future<void> initialize() async {}

  static const int defaultMemory = 512;
  static const List<int> memoryChoices = [512, 1024, 2048, 4096];
  static const int memory = 512;

  static const int defaultPreload = 4;
  static const List<int> preloadChoices = [4, 16, 32, 64];
  static const int preload = 4;

  static const int defaultConnections = 100;
  static const List<int> connectionChoices = [100, 200, 300, 500];
  static const int connections = 100;

  static List<String> trackersIn(String text) => const [];
  static List<String> get yourTrackers => const [];

  @visibleForTesting
  static Map<String, Object> get debugEngineSettings => const {};

  static void warmUp() {}

  static Future<String> holdForDownload(
    String infoHash,
    int fileIndex, {
    List<String> trackers = const [],
    String? title,
  }) async => throw UnsupportedError('Torrents are disabled in this build');

  static Future<void> downloadDone(String infoHash) async {}

  static Future<({String path, int length})?> fileOf(String infoHash, int fileIndex) async => null;

  static void prepare(String infoHash, {List<String> trackers = const [], String? title}) {}

  static String magnet(String hash, {List<String> trackers = const [], String? title}) =>
      'magnet:?xt=urn:btih:${hash.toLowerCase()}';

  static Future<String> open(
    String infoHash, {
    int? fileIdx,
    String? filename,
    List<String> trackers = const [],
    String? title,
    int? season,
    int? episode,
    String? episodeTitle,
    AskTorrentFile? ask,
    Duration timeout = const Duration(seconds: 60),
  }) async => throw UnsupportedError('Torrents are disabled in this build');

  static Future<List<({String path, String url})>> subtitleFiles(String infoHash) async => const [];

  static Future<TorrentInfo?> stats(String infoHash) async => null;

  static Future<void> release(String infoHash) async {}

  static Future<void> forgetPrepared() async {}

  static Future<void> shutdown() async {}
}
