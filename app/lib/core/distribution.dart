import 'package:flutter/services.dart' show appFlavor;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// How this build reaches its users: the `play`, `github` and `mb` Android flavors (see docs/dev/ci.md).
enum Distribution {
  /// Google Play: the store updates the app, so there is no self-updater and no release polling.
  play,

  /// APK from GitHub releases with the in-app updater. Default for local builds and iOS.
  github,

  /// Personal build of a fork: no self-updater, updates are installed by hand.
  mb,
}

/// Either signal is enough for [Distribution.play] and [Distribution.mb], so that a `--flavor` build with a forgotten
/// `--dart-define=DISTRIBUTION` never ships the updater.
Distribution distributionFrom(String define, String? flavor) =>
    [Distribution.play, Distribution.mb].where((d) => define == d.name || flavor == d.name).firstOrNull ??
    Distribution.github;

/// Compile-time value of this build.
final Distribution buildDistribution = distributionFrom(
  const String.fromEnvironment('DISTRIBUTION', defaultValue: 'github'),
  appFlavor,
);

/// Overridden in tests.
final distributionProvider = Provider<Distribution>((ref) => buildDistribution);

/// Where the source of this build is published.
Uri sourceRepository(Distribution distribution) =>
    Uri.https('github.com', distribution == Distribution.mb ? '/mbochmann/paperdeck' : '/daschmidt1994/paperdeck');
