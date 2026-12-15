import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

const String kAppManifestUrl =
    'https://github.com/wzsg/obs-lan-display-app/releases/latest/download/latest.json';
const int kClientProtocolVersion = 1;

class ReadyAppUpdate {
  final String version;
  final String notes;
  final String?
  apkPath; // Non-null on Android once silently downloaded & verified
  final String releaseUrl;

  const ReadyAppUpdate({
    required this.version,
    required this.notes,
    required this.apkPath,
    required this.releaseUrl,
  });
}

class AppAutoUpdater {
  static const MethodChannel _channel = MethodChannel(
    'com.obslandisplay/updater',
  );
  static const Duration _checkInterval = Duration(minutes: 30);

  final ValueNotifier<ReadyAppUpdate?> readyUpdate =
      ValueNotifier<ReadyAppUpdate?>(null);

  String currentVersion = '1.0.0';
  Timer? _timer;
  bool _checkingOrDownloading = false;
  bool _disposed = false;

  Future<void> start() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (info.version.isNotEmpty) {
        currentVersion = info.version;
      }
    } catch (_) {}

    // Delay initial check slightly so mDNS & WebRTC startup get 100% priority
    Future<void>.delayed(const Duration(seconds: 3), () {
      if (!_disposed) checkAndStageSilently();
    });

    _timer?.cancel();
    _timer = Timer.periodic(_checkInterval, (_) {
      if (!_disposed) checkAndStageSilently();
    });
  }

  Future<void> checkAndStageSilently() async {
    if (_disposed || _checkingOrDownloading || readyUpdate.value != null) {
      return;
    }
    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) {
      return;
    }

    _checkingOrDownloading = true;
    try {
      final res = await http
          .get(Uri.parse(kAppManifestUrl))
          .timeout(const Duration(seconds: 15));

      if (res.statusCode == 404) {
        // No release published on GitHub yet
        return;
      }
      if (res.statusCode != 200) {
        return;
      }

      final manifest = jsonDecode(res.body) as Map<String, dynamic>;
      final remoteVersion = (manifest['version'] as String?)?.trim() ?? '';
      if (remoteVersion.isEmpty ||
          !isNewerSemver(remoteVersion, currentVersion)) {
        return;
      }

      final notes = (manifest['notes'] as String?) ?? '';
      final assets =
          (manifest['assets'] as Map<String, dynamic>?) ?? <String, dynamic>{};

      if (!Platform.isAndroid) {
        // iOS cannot self-install IPAs; surface version notification only
        readyUpdate.value = ReadyAppUpdate(
          version: remoteVersion,
          notes: notes,
          apkPath: null,
          releaseUrl:
              'https://github.com/wzsg/obs-lan-display-app/releases/latest',
        );
        return;
      }

      final isArm64 = Abi.current() == Abi.androidArm64;
      final selectedAsset = (isArm64 && assets.containsKey('android-arm64-v8a'))
          ? assets['android-arm64-v8a'] as Map<String, dynamic>?
          : (assets['android-universal'] as Map<String, dynamic>? ??
                assets['android-arm64-v8a'] as Map<String, dynamic>?);

      if (selectedAsset == null) return;

      final downloadUrl = (selectedAsset['url'] as String?)?.trim() ?? '';
      final expectedSha =
          (selectedAsset['sha256'] as String?)?.trim().toLowerCase() ?? '';
      if (downloadUrl.isEmpty) return;

      final tempRoot = await getTemporaryDirectory();
      final updatesDir = Directory('${tempRoot.path}/obs_app_updates');
      if (!await updatesDir.exists()) {
        await updatesDir.create(recursive: true);
      }

      final safeVer = remoteVersion.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      final targetFile = File(
        '${updatesDir.path}/obs-lan-display-$safeVer.apk',
      );
      final partFile = File('${targetFile.path}.part');

      // Clean up stale partial files or APKs from older versions
      await _cleanupOldUpdates(updatesDir, targetFile.path);

      // Reuse existing verified APK if already downloaded in a prior session
      if (await targetFile.exists()) {
        final existingSha = await _computeFileSha256(targetFile);
        if (expectedSha.isEmpty || existingSha == expectedSha) {
          if (!_disposed) {
            readyUpdate.value = ReadyAppUpdate(
              version: remoteVersion,
              notes: notes,
              apkPath: targetFile.path,
              releaseUrl: downloadUrl,
            );
          }
          return;
        }
        await targetFile.delete();
      }

      // Stream silent background download to .part file
      final client = http.Client();
      try {
        final req = http.Request('GET', Uri.parse(downloadUrl));
        final streamedRes = await client
            .send(req)
            .timeout(const Duration(seconds: 30));
        if (streamedRes.statusCode != 200) {
          return;
        }

        final sink = partFile.openWrite();
        try {
          await streamedRes.stream.pipe(sink);
        } finally {
          await sink.close();
        }
      } finally {
        client.close();
      }

      final actualSha = await _computeFileSha256(partFile);
      if (expectedSha.isNotEmpty && actualSha != expectedSha) {
        debugPrint(
          'APK SHA256 mismatch: expected $expectedSha, got $actualSha',
        );
        if (await partFile.exists()) await partFile.delete();
        return;
      }

      await partFile.rename(targetFile.path);

      if (!_disposed) {
        readyUpdate.value = ReadyAppUpdate(
          version: remoteVersion,
          notes: notes,
          apkPath: targetFile.path,
          releaseUrl: downloadUrl,
        );
      }
    } catch (e) {
      debugPrint('Silent update check skipped: $e');
    } finally {
      _checkingOrDownloading = false;
    }
  }

  Future<void> installReadyUpdate() async {
    final ready = readyUpdate.value;
    if (ready == null || ready.apkPath == null) return;
    await _channel.invokeMethod<String>('installApk', {'path': ready.apkPath});
  }

  Future<String> _computeFileSha256(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString().toLowerCase();
  }

  Future<void> _cleanupOldUpdates(Directory dir, String keepPath) async {
    try {
      await for (final entity in dir.list()) {
        if (entity is File && entity.path != keepPath) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    readyUpdate.dispose();
  }
}

/// Compares semantic versions like `1.2.0` vs `1.1.9` (ignoring leading `v` or `+build`).
bool isNewerSemver(String remote, String current) {
  List<int>? parseCore(String raw) {
    var s = raw.trim();
    if (s.startsWith('v') || s.startsWith('V')) {
      s = s.substring(1);
    }
    s = s.split('+').first.split('-').first;
    final parts = s.split('.');
    if (parts.isEmpty) return null;
    final nums = <int>[];
    for (var i = 0; i < 3; i++) {
      if (i < parts.length) {
        final n = int.tryParse(parts[i]);
        if (n == null) return null;
        nums.add(n);
      } else {
        nums.add(0);
      }
    }
    return nums;
  }

  final r = parseCore(remote);
  final c = parseCore(current);
  if (r == null || c == null) return false;
  for (var i = 0; i < 3; i++) {
    if (r[i] > c[i]) return true;
    if (r[i] < c[i]) return false;
  }
  return false;
}
