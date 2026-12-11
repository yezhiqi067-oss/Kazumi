import 'dart:convert';

import 'package:kazumi/request/config/api_endpoints.dart';

class ForkUpdateConfig {
  ForkUpdateConfig._();

  static const String owner = 'yezhiqi067-oss';
  static const String repo = 'Kazumi';
  static const String latestReleasePageUrl =
      'https://github.com/$owner/$repo/releases/latest';
  static const String latestReleaseApiUrl =
      'https://api.github.com/repos/$owner/$repo/releases/latest';
  static const String rawLatestMetaUrl =
      'https://raw.githubusercontent.com/$owner/$repo/release-meta/latest.json';

  static const List<String> latestMetaUrls = [
    '${ApiEndpoints.ghProxyMirror}$rawLatestMetaUrl',
    '${ApiEndpoints.ghfastMirror}$rawLatestMetaUrl',
    rawLatestMetaUrl,
    latestReleaseApiUrl,
  ];
}

/// Normalizes a release tag so version comparison never trips on `v` prefixes
/// or `+build` / `-prerelease` suffixes.
String normalizeReleaseVersionTag(String raw) {
  var value = raw.trim();
  if (value.startsWith('v') || value.startsWith('V')) {
    value = value.substring(1).trim();
  }
  final separatorIndex = value.indexOf(RegExp(r'[+-]'));
  if (separatorIndex >= 0) {
    value = value.substring(0, separatorIndex);
  }
  return value.trim();
}

Map<String, dynamic> normalizeForkReleaseData(Map<String, dynamic> raw) {
  final normalized = Map<String, dynamic>.from(raw);
  final rawTag = normalized['tag_name'];
  if (rawTag is String) {
    normalized['tag_name'] = normalizeReleaseVersionTag(rawTag);
  }

  final htmlUrl = normalized['html_url'];
  if (htmlUrl is! String || htmlUrl.trim().isEmpty) {
    normalized['html_url'] = ForkUpdateConfig.latestReleasePageUrl;
  }

  final rawAssets = normalized['assets'];
  if (rawAssets is List) {
    normalized['assets'] = [
      for (final entry in rawAssets)
        if (entry is Map) _normalizeAsset(Map<String, dynamic>.from(entry)),
    ];
  } else {
    normalized['assets'] = <Map<String, dynamic>>[];
  }

  return normalized;
}

Map<String, dynamic> _normalizeAsset(Map<String, dynamic> asset) {
  final browserUrl = (asset['browser_download_url'] as String?)?.trim() ?? '';
  final mirrorUrl = (asset['mirror_download_url'] as String?)?.trim() ?? '';
  if (mirrorUrl.isEmpty && browserUrl.startsWith('https://')) {
    asset['mirror_download_url'] = '${ApiEndpoints.ghProxyMirror}$browserUrl';
  }
  return asset;
}

List<T> resolveAvailableInstallationTypes<T>(
  List<T> platformTypes,
  bool Function(T type) hasAsset,
) {
  final filtered = platformTypes.where(hasAsset).toList();
  return filtered.isNotEmpty ? filtered : platformTypes;
}

Future<Map<String, dynamic>> fetchForkLatestRelease({
  required Future<String> Function(String url, {Map<String, dynamic> headers})
  getPlain,
  List<String> urls = ForkUpdateConfig.latestMetaUrls,
}) async {
  Object? lastError;
  StackTrace? lastStackTrace;
  for (final url in urls) {
    try {
      final uri = Uri.tryParse(url);
      final headers = uri != null && uri.host == 'api.github.com'
          ? const <String, dynamic>{'Accept': 'application/vnd.github+json'}
          : const <String, dynamic>{};
      final raw = await getPlain(url, headers: headers);
      final decoded = json.decode(raw);
      if (decoded is! Map) {
        throw const FormatException('Invalid update response');
      }
      final data = normalizeForkReleaseData(Map<String, dynamic>.from(decoded));
      final tagName = data['tag_name'];
      if (tagName is! String || tagName.isEmpty) {
        throw const FormatException('Missing release tag_name');
      }
      return data;
    } catch (e, st) {
      lastError = e;
      lastStackTrace = st;
    }
  }
  if (lastError != null && lastStackTrace != null) {
    Error.throwWithStackTrace(lastError, lastStackTrace);
  }
  throw Exception('Failed to fetch fork release metadata');
}
