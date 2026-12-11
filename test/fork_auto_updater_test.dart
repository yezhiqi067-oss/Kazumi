import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/update/auto_updater.dart';
import 'package:kazumi/services/update/fork_update_config.dart';
import 'package:kazumi/services/update/windows_portable_updater.dart';
import 'package:kazumi/utils/version.dart';
import 'package:path/path.dart' as p;

void main() {
  group('ForkUpdateConfig & metadata normalization', () {
    test('normalizes version tags and integrates with needUpdate', () {
      expect(normalizeReleaseVersionTag('2.4.10'), '2.4.10');
      expect(normalizeReleaseVersionTag('v2.4.10'), '2.4.10');
      expect(normalizeReleaseVersionTag('V2.4.9.1'), '2.4.9.1');
      expect(normalizeReleaseVersionTag('2.4.10+20410'), '2.4.10');
      expect(normalizeReleaseVersionTag('v2.4.10-beta.1'), '2.4.10');

      expect(
        needUpdate(
          normalizeReleaseVersionTag('2.4.9'),
          normalizeReleaseVersionTag('v2.4.10+20410'),
        ),
        isTrue,
      );
      expect(
        needUpdate(
          normalizeReleaseVersionTag('2.4.9'),
          normalizeReleaseVersionTag('2.4.9.1'),
        ),
        isTrue,
      );
      expect(
        needUpdate(
          normalizeReleaseVersionTag('2.4.9'),
          normalizeReleaseVersionTag('v2.4.9'),
        ),
        isFalse,
      );
    });

    test('normalizes assets, synthesizes mirror url, and fills fallback page', () {
      final normalized = normalizeForkReleaseData({
        'tag_name': 'v2.4.10',
        'html_url': '',
        'assets': [
          {
            'name': 'Kazumi_windows_2.4.10.zip',
            'browser_download_url':
                'https://github.com/yezhiqi067-oss/Kazumi/releases/download/2.4.10/Kazumi_windows_2.4.10.zip',
          },
          {
            'name': 'Kazumi_android_2.4.10.apk',
            'browser_download_url':
                'https://github.com/yezhiqi067-oss/Kazumi/releases/download/2.4.10/Kazumi_android_2.4.10.apk',
            'mirror_download_url':
                'https://custom.mirror.example/Kazumi_android_2.4.10.apk',
          },
        ],
      });

      expect(normalized['tag_name'], '2.4.10');
      expect(normalized['html_url'], ForkUpdateConfig.latestReleasePageUrl);

      final assets = normalized['assets'] as List<dynamic>;
      final winAsset = assets[0] as Map<String, dynamic>;
      final apkAsset = assets[1] as Map<String, dynamic>;

      expect(
        winAsset['mirror_download_url'],
        'https://gh-proxy.org/https://github.com/yezhiqi067-oss/Kazumi/releases/download/2.4.10/Kazumi_windows_2.4.10.zip',
      );
      expect(
        apkAsset['mirror_download_url'],
        'https://custom.mirror.example/Kazumi_android_2.4.10.apk',
      );
    });

    test('falls back across endpoints and sets GitHub Accept header', () async {
      final calls = <(String, Map<String, dynamic>)>[];
      final data = await fetchForkLatestRelease(
        urls: const [
          'https://gh-proxy.org/https://raw.githubusercontent.com/yezhiqi067-oss/Kazumi/release-meta/latest.json',
          'https://ghfast.top/https://raw.githubusercontent.com/yezhiqi067-oss/Kazumi/release-meta/latest.json',
          ForkUpdateConfig.latestReleaseApiUrl,
        ],
        getPlain: (url, {headers = const {}}) async {
          calls.add((url, headers));
          if (url.contains('gh-proxy.org')) {
            throw const SocketException('mirror unreachable');
          }
          if (url.contains('ghfast.top')) {
            return 'not-json';
          }
          return jsonEncode({
            'tag_name': 'v2.4.10',
            'assets': [
              {
                'name': 'Kazumi_windows_2.4.10.zip',
                'browser_download_url':
                    'https://github.com/yezhiqi067-oss/Kazumi/releases/download/2.4.10/Kazumi_windows_2.4.10.zip',
              },
            ],
          });
        },
      );

      expect(calls, hasLength(3));
      expect(calls[0].$2, isEmpty);
      expect(calls[1].$2, isEmpty);
      expect(calls[2].$1, ForkUpdateConfig.latestReleaseApiUrl);
      expect(calls[2].$2['Accept'], 'application/vnd.github+json');
      expect(data['tag_name'], '2.4.10');
    });

    test('filters platform installation types by available assets', () {
      final assets = [
        {
          'name': 'Kazumi_windows_2.4.10.zip',
          'browser_download_url':
              'https://github.com/yezhiqi067-oss/Kazumi/releases/download/2.4.10/Kazumi_windows_2.4.10.zip',
        },
      ];
      final filtered = resolveAvailableInstallationTypes(
        [InstallationType.windowsMsix, InstallationType.windowsPortable],
        (type) => getUpdateAssetForType(assets, type) != null,
      );
      expect(filtered, [InstallationType.windowsPortable]);

      final unmatched = resolveAvailableInstallationTypes(
        [InstallationType.linuxDeb, InstallationType.linuxTar],
        (type) => getUpdateAssetForType(assets, type) != null,
      );
      expect(
        unmatched,
        [InstallationType.linuxDeb, InstallationType.linuxTar],
      );
    });
  });

  group('Windows portable self-updater', () {
    test('checks install directory structure and write permissions', () async {
      final root = await Directory.systemTemp.createTemp('kazumi_updater_test_');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final appDir = Directory(p.join(root.path, 'Kazumi_windows_canary'));
      await appDir.create();
      expect(await canSelfUpdateInstallDir(appDir), isFalse);

      await File(p.join(appDir.path, 'kazumi.exe')).writeAsString('exe');
      expect(await canSelfUpdateInstallDir(appDir), isFalse);

      await Directory(p.join(appDir.path, 'data')).create();
      expect(await canSelfUpdateInstallDir(appDir), isTrue);
    });

    test('generates pure ASCII self-update script and valid CLI args', () {
      final script = buildWindowsSelfUpdateScript();
      expect(script.codeUnits.every((c) => c < 128), isTrue);
      expect(script, contains('ExtractToDirectory'));
      expect(script, contains('[System.IO.Directory]::Move'));
      expect(script, contains(r'data\app.so'));
      expect(script, contains('flutter_windows.dll'));
      expect(script, contains(r'$swappedToBackup'));

      final args = buildWindowsSelfUpdateArgs(
        scriptPath: r'C:\Temp\kazumi_self_update_1234.ps1',
        zipPath: r'C:\Temp\Kazumi_windows_2.4.10.zip',
        targetDir: r'D:\windows_outputs\Kazumi_windows_canary',
        exeName: 'kazumi.exe',
        parentPid: 1234,
      );
      expect(
        args,
        containsAllInOrder([
          '-File',
          r'C:\Temp\kazumi_self_update_1234.ps1',
          '-ZipPath',
          r'C:\Temp\Kazumi_windows_2.4.10.zip',
          '-TargetDir',
          r'D:\windows_outputs\Kazumi_windows_canary',
          '-ExeName',
          'kazumi.exe',
          '-ParentPid',
          '1234',
        ]),
      );
    });
  });
}
