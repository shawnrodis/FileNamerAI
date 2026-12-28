// Unit tests for the update helpers in lib/updater.dart.
//
// These cover the exact Mac-updater breakages fixed in v1.4.7
// (version comparison, exact versioned-asset selection, the
// macOS open-the-.dmg command) and the v1.4.12 auto-update:
// same-version patch fingerprint, per-asset dismiss, SHA-256
// digest verification, macOS bundle derivation + helper script
// (swap/quarantine/rollback, no escaped dollars), the Windows
// GUI update helper job, and the failed-update quarantine.
// Run with: flutter test (CI runs this in windows.yml).

import 'package:filenamer_ai_flutter/updater.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseUpdateVersion', () {
    test('strips a leading v', () {
      expect(parseUpdateVersion('v1.4.6'), [1, 4, 6]);
    });
    test('ignores a build suffix', () {
      expect(parseUpdateVersion('1.4.6+1'), [1, 4, 6]);
    });
    test('keeps multi-digit components numeric', () {
      expect(parseUpdateVersion('1.10.0'), [1, 10, 0]);
    });
  });

  group('updateVersionNewer', () {
    test('newer patch is an update', () {
      expect(updateVersionNewer('1.4.6', '1.4.5'), isTrue);
    });
    test('same version is not an update (no phantom re-offer)', () {
      expect(updateVersionNewer('1.4.6', '1.4.6'), isFalse);
    });
    test('older release is not an update (no downgrade)', () {
      expect(updateVersionNewer('1.4.5', '1.4.6'), isFalse);
    });
    test('numeric, not lexicographic: 1.10.0 > 1.9.0', () {
      expect(updateVersionNewer('1.10.0', '1.9.0'), isTrue);
      expect(updateVersionNewer('1.9.0', '1.10.0'), isFalse);
    });
    test('v prefix on the tag is tolerated', () {
      expect(updateVersionNewer('v1.4.6', '1.4.5'), isTrue);
    });
  });

  group('expectedUpdateAssetName', () {
    test('macOS gets the versioned dmg', () {
      expect(expectedUpdateAssetName('1.4.6', true), 'FileNamerAI-v1.4.6.dmg');
    });
    test('Windows gets the versioned installer', () {
      expect(
          expectedUpdateAssetName('1.4.6', false), 'FileNamerAI-Setup-v1.4.6.exe');
    });
  });

  group('selectUpdateAsset', () {
    final assets = [
      {'name': 'FileNamerAI-v1.4.6.dmg', 'browser_download_url': 'https://dl/dmg'},
      {'name': 'FileNamerAI-Windows.zip', 'browser_download_url': 'https://dl/zip'},
      {'name': 'FileNamerAI-Setup-v1.4.6.exe', 'browser_download_url': 'https://dl/exe'},
    ];

    test('macOS selects the dmg, never the zip or exe', () {
      final asset = selectUpdateAsset(
          assets, expectedUpdateAssetName('1.4.6', true));
      expect(asset?['name'], 'FileNamerAI-v1.4.6.dmg');
    });
    test('Windows selects the installer, never the zip or dmg', () {
      final asset = selectUpdateAsset(
          assets, expectedUpdateAssetName('1.4.6', false));
      expect(asset?['name'], 'FileNamerAI-Setup-v1.4.6.exe');
    });
    test('missing asset returns null', () {
      expect(selectUpdateAsset(assets, 'FileNamerAI-v9.9.9.dmg'), isNull);
      expect(selectUpdateAsset([], 'FileNamerAI-v1.4.6.dmg'), isNull);
    });
  });

  group('macOpenCommand', () {
    test('opens the downloaded dmg path', () {
      expect(macOpenCommand('/tmp/FileNamerAI-v1.4.6.dmg'),
          ['open', '/tmp/FileNamerAI-v1.4.6.dmg']);
    });
  });

  group('assetFingerprint / fingerprintFromAsset', () {
    test('name|size|updated_at|digest, Homestead format', () {
      expect(
          assetFingerprint('FileNamerAI-v1.4.12.dmg', 100,
              '2026-12-17T00:00:00Z', 'sha256:abc'),
          'FileNamerAI-v1.4.12.dmg|100|2026-12-17T00:00:00Z|sha256:abc');
    });
    test('from a GitHub asset map; missing fields degrade, not throw', () {
      expect(
          fingerprintFromAsset({
            'name': 'FileNamerAI-Setup-v1.4.12.exe',
            'size': 42,
            'updated_at': '2026-12-17T01:02:03Z',
            'digest': 'sha256:def',
          }),
          'FileNamerAI-Setup-v1.4.12.exe|42|2026-12-17T01:02:03Z|sha256:def');
      expect(fingerprintFromAsset({'name': 'x.exe'}), 'x.exe|0||');
      expect(fingerprintFromAsset({}), '|0||');
    });
    test('a same-version re-upload changes the fingerprint', () {
      final a = assetFingerprint(
          'FileNamerAI-v1.4.12.dmg', 100, '2026-12-17T00:00:00Z', 'sha256:a');
      final b = assetFingerprint(
          'FileNamerAI-v1.4.12.dmg', 101, '2026-12-17T02:00:00Z', 'sha256:b');
      expect(a == b, isFalse);
    });
  });

  group('patchAvailable', () {
    const installed = 'FileNamerAI-v1.4.12.dmg|100|t1|sha256:a';
    const patched = 'FileNamerAI-v1.4.12.dmg|101|t2|sha256:b';
    bool check(
            {String latest = '1.4.12',
            String current = '1.4.12',
            String base = installed,
            String dismissed = '',
            String fp = patched}) =>
        patchAvailable(
          latestVersion: latest,
          currentVersion: current,
          installedFingerprint: base,
          dismissedFingerprint: dismissed,
          latestFingerprint: fp,
        );

    test('same version, different fingerprint: patch available', () {
      expect(check(), isTrue);
    });
    test('same fingerprint as installed: no patch', () {
      expect(check(fp: installed), isFalse);
    });
    test('no baseline yet (first run): never a patch', () {
      expect(check(base: ''), isFalse);
    });
    test('dismissed exact asset: no patch', () {
      expect(check(dismissed: patched), isFalse);
    });
    test('a different asset after dismissing another: patch again', () {
      expect(
          check(
              dismissed: patched,
              fp: 'FileNamerAI-v1.4.12.dmg|102|t3|sha256:c'),
          isTrue);
    });
    test('newer version is an update, not a patch', () {
      expect(check(latest: '1.4.13'), isFalse);
    });
    test('older release is never a patch (no downgrade)', () {
      expect(check(latest: '1.4.11'), isFalse);
    });
  });

  group('shouldOfferUpdate (banner, dismiss per asset)', () {
    bool offer(
            {String latest = '1.4.13',
            String current = '1.4.12',
            String base = 'old|1|t|d',
            String dismissed = '',
            String fp = 'new|2|t|d'}) =>
        shouldOfferUpdate(
          latestVersion: latest,
          currentVersion: current,
          installedFingerprint: base,
          dismissedFingerprint: dismissed,
          latestFingerprint: fp,
        );

    test('newer version offered', () => expect(offer(), isTrue));
    test('dismissed exact asset silenced, even a newer version', () {
      expect(offer(dismissed: 'new|2|t|d'), isFalse);
    });
    test('re-uploaded asset after dismiss offered again', () {
      expect(offer(dismissed: 'new|2|t|d', fp: 'new|3|t2|d2'), isTrue);
    });
    test('same version same asset not offered', () {
      expect(offer(latest: '1.4.12', fp: 'old|1|t|d'), isFalse);
    });
    test('same-version patch offered', () {
      expect(offer(latest: '1.4.12'), isTrue);
    });
    test('older release never offered', () {
      expect(offer(latest: '1.4.11'), isFalse);
    });
  });

  group('sha256 digest verification', () {
    const hex =
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
    test('parses a GitHub sha256 digest', () {
      expect(expectedSha256('sha256:$hex'), hex);
      expect(expectedSha256('SHA256:${hex.toUpperCase()}'), hex);
    });
    test('absent or malformed digest: nothing to verify against', () {
      expect(expectedSha256(''), isNull);
      expect(expectedSha256('md5:abc'), isNull);
      expect(expectedSha256('sha256:nothex'), isNull);
      expect(sha256Matches('', hex), isFalse);
    });
    test('match and mismatch', () {
      expect(sha256Matches('sha256:$hex', hex), isTrue);
      expect(sha256Matches('sha256:$hex', hex.toUpperCase()), isTrue);
      expect(
          sha256Matches(
              'sha256:$hex',
              '0000000000000000000000000000000000000000000000000000000000000000'),
          isFalse);
    });
  });

  group('macBundleFromExe', () {
    test('derives the bundle from the executable inside it', () {
      expect(
          macBundleFromExe(
              '/Applications/FileNamerAI.app/Contents/MacOS/filenamer_ai_flutter'),
          '/Applications/FileNamerAI.app');
      expect(
          macBundleFromExe(
              '/Users/x/Downloads/FileNamerAI.app/Contents/MacOS/filenamer_ai_flutter'),
          '/Users/x/Downloads/FileNamerAI.app');
    });
    test('bare dev binary / wrong layout: manual fallback', () {
      expect(macBundleFromExe('/tmp/filenamer_ai_flutter'), isNull);
      expect(
          macBundleFromExe('/Applications/FileNamerAI.app/filenamer_ai_flutter'),
          isNull);
      expect(macBundleFromExe('filenamer_ai_flutter'), isNull);
    });
  });

  group('macUpdateHelperScript', () {
    test('waits, swaps, strips quarantine, verifies, relaunches, rolls back',
        () {
      for (final needle in [
        'kill -0',
        'mv "\$TARGET" "\$BACKUP"',
        'mv "\$STAGED" "\$TARGET"',
        'xattr -dr com.apple.quarantine',
        'Contents/MacOS/\$EXE_NAME',
        'rollback',
        'open "\$TARGET"',
        'mv -f "\$PENDING" "\$MARKER"',
      ]) {
        expect(macUpdateHelperScript.contains(needle), isTrue,
            reason: 'helper missing $needle');
      }
    });
    test('no backslash-escaped dollars (the old broken-script bug)', () {
      expect(macUpdateHelperScript.contains(r'\$'), isFalse);
    });
    test('paths come from argv, never interpolated', () {
      expect(macUpdateHelperScript.contains('PID="\$1"'), isTrue);
      expect(macUpdateHelperScript.contains('TARGET="\$2"'), isTrue);
    });
  });

  group('windows GUI update helper job', () {
    test('update job carries every helper field, paths verbatim', () {
      final job = windowsUpdateHelperJob(
        pid: 1234,
        installerPath:
            r'C:\Users\x y\Temp\FileNamerAI-Setup-v1.4.13.exe',
        installDir: r'C:\Users\x y\AppData\Local\FileNamerAI',
        exePath:
            r'C:\Users\x y\AppData\Local\FileNamerAI\filenamer_ai_flutter.exe',
        pendingMarker: r'C:\Users\x y\pending.txt',
        installedMarker: r'C:\Users\x y\installed.txt',
        backupDir: r'C:\Users\x y\Temp\FileNamerAI-rollback',
        expectedVersion: '1.4.13',
      );
      expect(job['mode'], 'update');
      expect(job['pid'], 1234);
      expect(job['expected_version'], '1.4.13');
      // Spaces/% in paths are fine: JSON, never a batch file.
      expect(job['install_dir'], contains('x y'));
    });
    test('rollback job restores the backup and relaunches', () {
      final job = windowsRollbackHelperJob(
        pid: 42,
        installDir: r'C:\Users\x\AppData\Local\FileNamerAI',
        exePath:
            r'C:\Users\x\AppData\Local\FileNamerAI\filenamer_ai_flutter.exe',
        backupDir: r'C:\Users\x\AppData\Local\Temp\FileNamerAI-rollback',
      );
      expect(job['mode'], 'rollback');
      expect(job['backup_dir'], endsWith('FileNamerAI-rollback'));
    });
  });

  group('updateQuarantineBlocks', () {
    const fp = 'FileNamerAI-Setup-v1.4.13.exe|1|t|sha256:aaa';
    const now = 1000000000000;
    bool blocks({
      bool manual = false,
      String fingerprint = fp,
      String failedFingerprint = fp,
      int failedCount = 2,
      int failedAtMs = now - 3600000,
      int nowMs = now,
    }) =>
        updateQuarantineBlocks(
          manual: manual,
          fingerprint: fingerprint,
          failedFingerprint: failedFingerprint,
          failedCount: failedCount,
          failedAtMs: failedAtMs,
          nowMs: nowMs,
        );
    test('same fingerprint, two failures, inside 24h: blocked', () {
      expect(blocks(), isTrue);
      expect(blocks(failedCount: 5), isTrue);
    });
    test('manual always installs; one failure never blocks', () {
      expect(blocks(manual: true), isFalse);
      expect(blocks(failedCount: 1), isFalse);
      expect(blocks(failedCount: 0), isFalse);
    });
    test('a new fingerprint is never blocked by the old one', () {
      expect(
          blocks(
              fingerprint:
                  'FileNamerAI-Setup-v1.4.13.exe|2|t|sha256:bbb'),
          isFalse);
    });
    test('expiry: at/after 24h it retries, never permanent', () {
      expect(
          blocks(
              failedAtMs:
                  now - updateQuarantineWindow.inMilliseconds + 1),
          isTrue);
      expect(
          blocks(
              failedAtMs: now - updateQuarantineWindow.inMilliseconds),
          isFalse);
      expect(blocks(failedAtMs: now - 7 * 24 * 3600000), isFalse);
    });
    test('legacy no-timestamp quarantine retries', () {
      expect(blocks(failedAtMs: 0), isFalse);
    });
  });

  group('fleet auto-update helpers', () {
    test('check delay: 10 min, backoff, jitter bounds', () {
      expect(updateCheckDelay(0, 0.5), const Duration(minutes: 10));
      expect(updateCheckDelay(1, 0.5), const Duration(minutes: 10));
      expect(updateCheckDelay(2, 0.5), const Duration(minutes: 20));
      expect(updateCheckDelay(3, 0.5), const Duration(minutes: 40));
      expect(updateCheckDelay(9, 0.5), const Duration(minutes: 60));
      expect(updateCheckDelay(0, 0).inSeconds, 480);
      expect(updateCheckDelay(0, 1).inSeconds, 720);
    });
    test('machine role for the diagnostics line', () {
      expect(machineRole('SERVER-SHAWNR'), 'server');
      expect(machineRole('DESKTOP-SHAWNR'), 'client');
      expect(machineRole('BOSS MAC'), 'client');
    });
    test('background download pacing holds the low-I/O rate', () {
      // 8 MiB in 1s at a 4 MiB/s cap: wait ~1s more.
      expect(
          backgroundPacingDelay(
              bytesSoFar: 8 * 1024 * 1024,
              elapsed: const Duration(seconds: 1)),
          const Duration(seconds: 1));
      // At or below the rate: no wait.
      expect(
          backgroundPacingDelay(
              bytesSoFar: 4 * 1024 * 1024,
              elapsed: const Duration(seconds: 1)),
          Duration.zero);
      expect(
          backgroundPacingDelay(
              bytesSoFar: 1024, elapsed: const Duration(minutes: 1)),
          Duration.zero);
      expect(
          backgroundPacingDelay(bytesSoFar: 0, elapsed: Duration.zero),
          Duration.zero);
    });
    test('rate limit delay: retry-after, reset, cap', () {
      final now = DateTime.utc(2026, 12, 24, 12);
      expect(
          rateLimitDelay(retryAfterSeconds: '90', nowUtc: now),
          const Duration(seconds: 90));
      expect(
          rateLimitDelay(retryAfterSeconds: '99999', nowUtc: now),
          const Duration(hours: 2));
      final reset =
          (now.add(const Duration(minutes: 30)).millisecondsSinceEpoch ~/ 1000)
              .toString();
      expect(rateLimitDelay(resetEpochSeconds: reset, nowUtc: now),
          const Duration(minutes: 30, seconds: 5));
      expect(rateLimitDelay(nowUtc: now), isNull);
    });
    test('first-launch guard: proceed once, then rollback', () {
      expect(firstLaunchDecision(0), FirstLaunchDecision.proceed);
      expect(firstLaunchDecision(1), FirstLaunchDecision.rollback);
      expect(firstLaunchDecision(3), FirstLaunchDecision.rollback);
    });
    test('changelog excerpt strips markdown, caps length', () {
      expect(changelogExcerpt('\n## **Automatic updates**\n\n- detail'),
          'Automatic updates');
      expect(changelogExcerpt(''), '');
      expect(changelogExcerpt('x' * 300).length, 218);
    });
    test('mac rollback script restores the backup and relaunches', () {
      expect(macRollbackHelperScript.contains(r'mv "$BACKUP" "$TARGET"'),
          isTrue);
      expect(macRollbackHelperScript.contains(r'\$'), isFalse);
      // Install helper keeps the backup for the guard.
      expect(macUpdateHelperScript.contains('kept until'), isTrue);
    });
  });

  group('update-detection audit', () {
    test('only a real rate limit counts as one', () {
      expect(isRateLimitResponse(statusCode: 429), isTrue);
      expect(
          isRateLimitResponse(statusCode: 403, remaining: '0'), isTrue);
      expect(
          isRateLimitResponse(statusCode: 403, retryAfter: '60'), isTrue);
      expect(
          isRateLimitResponse(statusCode: 403, remaining: '57'), isFalse);
      expect(isRateLimitResponse(statusCode: 403), isFalse);
      expect(isRateLimitResponse(statusCode: 500), isFalse);
    });
    test('drafts and prereleases are never usable', () {
      expect(releaseIsUsable(draft: false, prerelease: false), isTrue);
      expect(releaseIsUsable(draft: true, prerelease: false), isFalse);
      expect(releaseIsUsable(draft: false, prerelease: true), isFalse);
    });
    test('re-baseline: first sighting and installed-after-upload', () {
      final assetAt = DateTime.utc(2026, 12, 28, 10);
      bool check(String fp, DateTime? marker) => shouldRebaselineInstalled(
            sameVersion: true,
            installedFingerprint: fp,
            expectedAssetName: 'App-Setup-v1.0.0.exe',
            installMarkerTime: marker,
            assetUpdatedAt: assetAt,
          );
      // First sighting / other version baseline.
      expect(check('', null), isTrue);
      expect(check('App-Setup-v0.9.0.exe|1|t|d', null), isTrue);
      // Installed before the asset upload: patch is offered.
      expect(
          check('App-Setup-v1.0.0.exe|1|t|old',
              DateTime.utc(2026, 12, 28, 9)),
          isFalse);
      // Manual install after upload: re-baseline, no self-reinstall.
      expect(
          check('App-Setup-v1.0.0.exe|1|t|old',
              DateTime.utc(2026, 12, 28, 11)),
          isTrue);
      // Newer version never re-baselines.
      expect(
          shouldRebaselineInstalled(
            sameVersion: false,
            installedFingerprint: '',
            expectedAssetName: 'App-Setup-v1.0.0.exe',
            installMarkerTime: null,
            assetUpdatedAt: assetAt,
          ),
          isFalse);
    });
  });

  group('updater button lock', () {
    test('locked while pressed/checking/downloading/installing', () {
      bool locked(
              {bool pressed = false,
              bool checking = false,
              bool downloading = false,
              bool installing = false}) =>
          updateActionLocked(
              pressed: pressed,
              checking: checking,
              downloading: downloading,
              installing: installing);
      expect(locked(), isFalse);
      expect(locked(pressed: true), isTrue);
      expect(locked(checking: true), isTrue);
      expect(locked(downloading: true), isTrue);
      expect(locked(installing: true), isTrue);
    });
    test('locked label carries progress', () {
      expect(
          updateLockedLabel(
              checking: false,
              downloading: true,
              installing: false,
              progress: 0.42),
          'Downloading 42%');
      expect(
          updateLockedLabel(
              checking: true,
              downloading: false,
              installing: false,
              progress: 0),
          'Checking…');
      expect(
          updateLockedLabel(
              checking: false,
              downloading: false,
              installing: true,
              progress: 1),
          'Installing…');
    });
  });
}
