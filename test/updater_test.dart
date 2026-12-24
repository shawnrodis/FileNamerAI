// Unit tests for the update helpers in lib/updater.dart.
//
// These cover the exact Mac-updater breakages fixed in v1.4.7
// (version comparison, exact versioned-asset selection, the
// macOS open-the-.dmg command) and the v1.4.12 auto-update:
// same-version patch fingerprint, per-asset dismiss, SHA-256
// digest verification, macOS bundle derivation + helper script
// (swap/quarantine/rollback, no escaped dollars), and the
// Windows silent-install bat.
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

  group('windows update bat', () {
    final bat = windowsUpdateBatScript(
      pid: 1234,
      installerPath:
          r'C:\Users\x\AppData\Local\Temp\FileNamerAI-Setup-v1.4.13.exe',
      installDir: r'C:\Users\x\AppData\Local\FileNamerAI',
      exePath:
          r'C:\Users\x\AppData\Local\FileNamerAI\filenamer_ai_flutter.exe',
      pendingMarker: r'C:\Users\x\pending.txt',
      installedMarker: r'C:\Users\x\installed.txt',
      backupDir: r'C:\Users\x\AppData\Local\Temp\FileNamerAI-rollback',
      expectedVersion: '1.4.13',
    );

    test('waits for the app, installs silently, relaunches', () {
      expect(bat.contains('Wait-Process -Id %FNAI_PID%'), isTrue);
      expect(bat.contains('set "FNAI_PID=1234"'), isTrue);
      // /S silent, /D= install folder last and unquoted (NSIS rule).
      expect(bat.contains('"%FNAI_INSTALLER%" /S /D=%FNAI_INSTDIR%'), isTrue);
      expect(bat.contains('start "" "%FNAI_EXE%"'), isTrue);
    });
    test('marker promoted only on proof, deleted on failure', () {
      expect(bat.contains('move /Y "%FNAI_PENDING%" "%FNAI_MARKER%"'),
          isTrue);
      expect(bat.contains('del "%FNAI_PENDING%"'), isTrue);
      // Proof: exit code, exe present, version.txt at the
      // expected version and changed from the old marker.
      expect(bat.contains('set FNAI_RC=%ERRORLEVEL%'), isTrue);
      expect(bat.contains('if not "%FNAI_RC%"=="0" goto failed'), isTrue);
      expect(bat.contains('version.txt'), isTrue);
      expect(
          bat.contains('if not "%FNAI_NEWVER%"=="%FNAI_VERSION%" goto failed'),
          isTrue);
      expect(bat.contains('set "FNAI_VERSION=1.4.13"'), isTrue);
    });
    test('backs up first, rolls back on failure, keeps backup', () {
      expect(
          bat.contains(
              'robocopy "%FNAI_INSTDIR%" "%FNAI_BACKUP%" /E'),
          isTrue);
      expect(
          bat.contains(
              'robocopy "%FNAI_BACKUP%" "%FNAI_INSTDIR%" /MIR'),
          isTrue);
      // Backup survives a proven install (first-launch guard).
      final relaunch = bat.indexOf(':relaunch');
      expect(bat.substring(relaunch).contains('rmdir'), isFalse);
    });
    test('paths safe/unsafe for embedding in a bat', () {
      expect(windowsPathSafeForBat(r'C:\Users\x\File Namer AI'), isTrue);
      expect(windowsPathSafeForBat(r'C:\Users\%USERNAME%\app'), isFalse);
      expect(windowsPathSafeForBat('C:\\Users\\"x"\\app'), isFalse);
      expect(windowsPathSafeForBat(''), isFalse);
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
    test('quiet window Tue-Sat 12:30-21:00 ET (EST and EDT)', () {
      // Thu 2026-12-24 17:00 UTC = 12:00 EST: before window.
      expect(inQuietRestartWindow(DateTime.utc(2026, 12, 24, 17)), isFalse);
      // 18:00 UTC = 13:00 EST Thu: inside.
      expect(inQuietRestartWindow(DateTime.utc(2026, 12, 24, 18)), isTrue);
      // Fri 02:00 UTC = Thu 21:00 EST: window ended.
      expect(inQuietRestartWindow(DateTime.utc(2026, 12, 25, 2)), isFalse);
      // Sun 18:00 UTC = 13:00 EST Sun: not a work day.
      expect(inQuietRestartWindow(DateTime.utc(2026, 12, 27, 18)), isFalse);
      // Mon 18:00 UTC: not a work day.
      expect(inQuietRestartWindow(DateTime.utc(2026, 12, 28, 18)), isFalse);
      // Sat 18:00 UTC = 13:00 EST Sat: inside.
      expect(inQuietRestartWindow(DateTime.utc(2026, 12, 26, 18)), isTrue);
      // EDT: Thu 2026-07-02 17:00 UTC = 13:00 EDT: inside;
      // 16:00 UTC = 12:00 EDT: before.
      expect(inQuietRestartWindow(DateTime.utc(2026, 7, 2, 17)), isTrue);
      expect(inQuietRestartWindow(DateTime.utc(2026, 7, 2, 16)), isFalse);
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
    test('rollback scripts restore the backup and relaunch', () {
      final bat = windowsRollbackBatScript(
        pid: 42,
        installDir: r'C:\Users\x\AppData\Local\FileNamerAI',
        exePath:
            r'C:\Users\x\AppData\Local\FileNamerAI\filenamer_ai_flutter.exe',
        backupDir: r'C:\Users\x\AppData\Local\Temp\FileNamerAI-rollback',
      );
      expect(bat.contains('robocopy "%FNAI_BACKUP%" "%FNAI_INSTDIR%" /MIR'),
          isTrue);
      expect(bat.contains('start "" "%FNAI_EXE%"'), isTrue);
      expect(macRollbackHelperScript.contains(r'mv "$BACKUP" "$TARGET"'),
          isTrue);
      expect(macRollbackHelperScript.contains(r'\$'), isFalse);
      // Install helper keeps the backup for the guard.
      expect(macUpdateHelperScript.contains('kept until'), isTrue);
    });
  });
}
