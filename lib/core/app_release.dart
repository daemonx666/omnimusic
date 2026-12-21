import 'dart:io';

import 'package:pub_semver/pub_semver.dart';

import 'db/store.dart';
import 'plugins/package.dart';

/// Keep in step with `version` in pubspec.yaml. A test compares the two.
const appVersion = '1.0.0';
const _repository = 'daemonx666/omnimusic';
const appProjectUrl = 'https://github.com/$_repository';

class AppRelease {
  final String version, notes;
  final Uri page;
  const AppRelease(this.version, this.notes, this.page);

  /// Returns null for drafts, previews and versions that are not newer.
  static AppRelease? parse(Json row, {String current = appVersion}) {
    if (row['draft'] == true || row['prerelease'] == true) return null;
    final tag = row['tag_name'];
    if (tag is! String) throw const FormatException('Release tag');
    final Version version;
    try {
      version = Version.parse(tag.replaceFirst(RegExp('^v'), ''));
    } on FormatException {
      throw const FormatException('Release tag');
    }
    if (version <= Version.parse(current)) return null;
    final notes = row['body'];
    return AppRelease(
      '$version',
      notes is String
          ? notes.substring(0, notes.length.clamp(0, 1600)).trim()
          : '',
      // Build the address here. A response must not choose where to send users.
      Uri.https('github.com', '/$_repository/releases/tag/$tag'),
    );
  }
}

/// Reads the latest published version only. Nothing is downloaded, and the
/// request carries no library or device information.
Future<AppRelease?> latestAppRelease({
  Future<Json> Function(String path) fetch = github,
}) async {
  try {
    return AppRelease.parse(await fetch('repos/$_repository/releases/latest'));
  } on HttpException catch (e) {
    // No release has been published yet.
    if (e.message == 'HTTP 404') return null;
    rethrow;
  }
}
