// Unit tests for the diagnostics log in lib/diagnostics.dart:
// rotation cap, single-line formatting, buffered append, the
// on/off toggle, and that logging failures never throw.
// Run with: flutter test (CI runs this in windows.yml).

import 'dart:convert';
import 'dart:io';

import 'package:filenamer_ai_flutter/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('trimLogToCap', () {
    test('content under the cap is unchanged', () {
      expect(trimLogToCap('a\nb\n', 1024), 'a\nb\n');
    });
    test('keeps newest whole lines within the cap', () {
      final content = List.generate(100, (i) => 'line-$i').join('\n');
      final trimmed = trimLogToCap(content, 64);
      expect(utf8.encode(trimmed).length, lessThanOrEqualTo(64));
      expect(trimmed.endsWith('line-99'), isTrue);
      expect(trimmed.contains('line-0\n'), isFalse);
    });
    test('a single enormous line is truncated, not kept whole', () {
      final trimmed = trimLogToCap('x' * 10000, 100);
      expect(utf8.encode(trimmed).length, lessThanOrEqualTo(100));
    });
  });

  group('formatLogLine', () {
    test('flattens newlines so entries cannot be forged', () {
      final line = formatLogLine(DateTime(2026, 12, 19), 'a\nb\r\nc');
      expect(line.contains('\n'), isFalse);
      expect(line.endsWith('a b c'), isTrue);
    });
  });

  group('DiagnosticsLog', () {
    late Directory dir;
    late File file;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('diag_test_');
      file = File('${dir.path}/log.txt');
    });
    tearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('buffers then appends on flush', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      log.log('hello');
      expect(file.existsSync(), isFalse);
      log.flush();
      expect(file.readAsStringSync(), contains('hello'));
      log.log('again');
      log.flush();
      final text = file.readAsStringSync();
      expect(text, contains('hello'));
      expect(text, contains('again'));
    });

    test('disabled log writes nothing', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: false);
      log.log('secret');
      log.flush();
      expect(file.existsSync(), isFalse);
      expect(log.readAll(), '');
    });

    test('toggling off leaves a marker, then stops', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      log.log('before');
      log.setEnabled(false);
      log.log('after');
      log.flush();
      final text = file.readAsStringSync();
      expect(text, contains('before'));
      expect(text, contains('turned off'));
      expect(text, isNot(contains('after')));
    });

    test('rotation keeps the file at or under the cap', () {
      // Pre-fill past the cap, then write: oldest lines drop.
      final filler = List.generate(60000, (i) => 'old line $i padding')
          .join('\n');
      file.writeAsStringSync('$filler\n');
      expect(file.lengthSync(), greaterThan(diagnosticsMaxBytes));
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      log.log('newest entry');
      log.flush();
      expect(file.lengthSync(), lessThanOrEqualTo(diagnosticsMaxBytes));
      expect(file.readAsStringSync(), contains('newest entry'));
    });

    test('unwritable path never throws', () {
      final bad = File(dir.path); // a directory: writes must fail soft
      final log = DiagnosticsLog()..init(bad, loggingEnabled: true);
      log.log('x');
      log.flush(); // must not throw
      expect(log.readAll(), isA<String>());
    });

    test('log lines redact profile paths and UNC hosts', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      log.log(r'failed C:\Users\someone\Docs\a.pdf on \\NASBOX\share\b.pdf');
      final text = log.readAll();
      expect(text, isNot(contains('someone')));
      expect(text, isNot(contains('NASBOX')));
      expect(text, contains('a.pdf'));
    });

    test('tail returns only the newest lines', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      for (var i = 0; i < 10; i++) {
        log.log('entry $i');
      }
      final tail = log.tail(maxLines: 3);
      expect(tail, contains('entry 9'));
      expect(tail, isNot(contains('entry 0')));
    });

    test('readAll flushes the buffer first', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      log.log('buffered line');
      expect(log.readAll(), contains('buffered line'));
    });
  });

  group('redactSensitive', () {
    test('env profile paths become ~ / %APPDATA%', () {
      final out = redactSensitive(
        r'C:\Users\bob\AppData\Roaming\App\x.log and C:\Users\bob\a.txt',
        env: {
          'USERPROFILE': r'C:\Users\bob',
          'APPDATA': r'C:\Users\bob\AppData\Roaming',
        },
      );
      expect(out, isNot(contains('bob')));
      expect(out, contains(r'%APPDATA%'));
    });
    test('mac home paths are redacted', () {
      expect(redactSensitive('/Users/bob/Downloads/a.txt', env: {}),
          '/Users/<user>/Downloads/a.txt');
    });
  });

  group('writeCrashReport', () {
    test('timestamped name, never overwrites, redacted, has tail', () {
      final dir = Directory.systemTemp.createTempSync('crash_test_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final when = DateTime(2026, 12, 27, 1, 2, 3);
      final a = writeCrashReport(
        dir: dir,
        appName: 'FileNamerAI',
        version: '1.4.13',
        kind: 'test',
        error: r'boom in C:\Users\bob\x',
        stack: StackTrace.current,
        logTail: 'last log line',
        now: when,
      );
      final b = writeCrashReport(
        dir: dir,
        appName: 'FileNamerAI',
        version: '1.4.13',
        kind: 'test',
        error: 'boom again',
        now: when,
      );
      expect(a, isNotNull);
      expect(b, isNotNull);
      expect(a!.path, endsWith('FileNamerAI-crash-20261227-010203.log'));
      expect(b!.path, endsWith('FileNamerAI-crash-20261227-010203-2.log'));
      final body = a.readAsStringSync();
      expect(body, contains('version: 1.4.13'));
      expect(body, contains('last log line'));
      expect(body, isNot(contains(r'C:\Users\bob')));
    });
  });

  group('CrashThrottle', () {
    test('dedupes same signature and caps per session', () {
      final t = CrashThrottle(maxPerSession: 2);
      final now = DateTime(2026, 12, 27);
      expect(t.allow('a', now), isTrue);
      expect(t.allow('a', now.add(const Duration(seconds: 5))), isFalse);
      expect(t.allow('b', now), isTrue);
      expect(t.allow('c', now), isFalse);
    });
  });

  group('buildSendLogIssueUrl', () {
    test('redacts paths, emails, ips and tokens', () {
      final url = buildSendLogIssueUrl(
        repo: 'shawnrodis/Example',
        appName: 'Example',
        version: '1.2.3',
        os: 'windows',
        logText: r'open C:\Users\someone\doc.pdf failed' '\n'
            r'unc \\fileserver\share\x.pdf /Users/someone/y.pdf' '\n'
            'mail person@example.com from 192.168.1.20 '
            'token ghp_abc123XYZ ollama 127.0.0.1:11434',
      );
      expect(url, startsWith(
          'https://github.com/shawnrodis/Example/issues/new?title='));
      for (final leaked in [
        'someone', 'fileserver', 'person@example.com',
        '192.168.1.20', 'ghp_abc123XYZ',
      ]) {
        expect(url, isNot(contains(leaked)), reason: leaked);
      }
      expect(url.length, lessThanOrEqualTo(sendLogUrlMax));
    });

    test('huge log is truncated, newest lines kept', () {
      final big = List.generate(
          5000, (i) => 'line $i some diagnostics text here').join('\n');
      final url = buildSendLogIssueUrl(
        repo: 'shawnrodis/Example',
        appName: 'Example',
        version: '1.2.3',
        os: 'macos',
        logText: big,
      );
      expect(url.length, lessThanOrEqualTo(sendLogUrlMax));
      expect(Uri.decodeQueryComponent(url), contains('line 4999'));
      expect(Uri.decodeQueryComponent(url), isNot(contains('line 0 ')));
    });

    test('empty log still opens a usable form', () {
      final url = buildSendLogIssueUrl(
        repo: 'shawnrodis/Example',
        appName: 'Example',
        version: '1.2.3',
        os: 'windows',
        logText: '',
      );
      expect(Uri.decodeQueryComponent(url), contains('log was empty'));
    });
  });

  group('buildCopyLogText', () {
    final now = DateTime(2026, 12, 28, 11, 30);
    test('header, newest whole lines, ~24000 cap', () {
      final log = List.generate(
              5000, (i) => 'line $i some diagnostics text here')
          .join('\n');
      final text = buildCopyLogText('$log\n', now: now);
      expect(text.length, lessThanOrEqualTo(copyLogMaxChars));
      expect(
          text,
          startsWith('File Namer AI diagnostics (copied '
              '2026-12-28T11:30:00.000, newest '));
      expect(text, contains('of 5000 lines)'));
      expect(text, contains('line 4999'));
      expect(text, isNot(contains('line 0 ')));
      // Whole lines only: every body line is a full log line.
      for (final line in text.split('\n').skip(1)) {
        expect(line, matches(RegExp(r'^line \d+ some diagnostics text here$')));
      }
    });
    test('short log copies whole, counted exactly', () {
      final text = buildCopyLogText('one\ntwo\n', now: now);
      expect(text, contains('newest 2 of 2 lines'));
      expect(text.endsWith('one\ntwo'), isTrue);
    });
    test('sanitizes paths, emails, ips and tokens', () {
      final text = buildCopyLogText(
        r'open C:\Users\someone\doc.pdf failed' '\n'
        'mail person@example.com from 192.168.1.20 '
        'token ghp_abc123XYZ ollama 127.0.0.1:11434',
        now: now,
      );
      for (final leaked in [
        'someone', 'person@example.com', '192.168.1.20', 'ghp_abc123XYZ',
      ]) {
        expect(text, isNot(contains(leaked)), reason: leaked);
      }
      expect(text, contains('127.0.0.1'));
    });
    test('empty log copies nothing; one huge line keeps its tail', () {
      expect(buildCopyLogText('', now: now), '');
      expect(buildCopyLogText('\n\n', now: now), '');
      final text = buildCopyLogText('x' * 100000, now: now);
      expect(text.length, lessThanOrEqualTo(copyLogMaxChars));
      expect(text, contains('newest 1 of 1 lines'));
    });
  });

  group('health summary + stall watchdog', () {
    test('health line carries version/build/os/uptime/update', () {
      final line = healthSummaryLine(
        appName: 'FileNamerAI',
        version: '1.4.13',
        build: 'abc123',
        os: 'windows 10.0',
        uptime: const Duration(minutes: 90),
        updateStatus: 'Up to date (v1.4.13).',
      );
      expect(line, startsWith('health: app=FileNamerAI '));
      expect(line, contains('version=1.4.13'));
      expect(line, contains('build=abc123'));
      expect(line, contains('os=windows 10.0'));
      expect(line, contains('uptime=1.5h'));
      expect(line, contains('update=Up to date'));
      expect(line.contains('\n'), isFalse);
    });
    test('copy text leads with the health line, cap holds', () {
      final text = buildCopyLogText('one\ntwo\n',
          now: DateTime(2026, 12, 30), healthLine: 'health: x');
      expect(text.split('\n').first, 'health: x');
      final big = buildCopyLogText('x' * 100000,
          now: DateTime(2026, 12, 30), healthLine: 'health: x');
      expect(big.length, lessThanOrEqualTo(copyLogMaxChars));
      expect(big.split('\n').first, 'health: x');
    });
    test('send log leads its log block with the health line', () {
      final url = buildSendLogIssueUrl(
        repo: 'shawnrodis/Example',
        appName: 'Example',
        version: '1.2.3',
        os: 'windows',
        logText: 'a log line',
        healthLine: 'health: app=Example version=1.2.3',
      );
      expect(Uri.decodeQueryComponent(url),
          contains('```\nhealth: app=Example'));
    });
    test('stall over 2s logs once, deduped 60s', () {
      final w = UiStallWatchdog();
      final t0 = DateTime(2026, 12, 30, 12);
      expect(w.allow(const Duration(seconds: 2), t0), isFalse);
      expect(
          w.allow(const Duration(milliseconds: 2500), t0), isTrue);
      expect(
          w.allow(const Duration(seconds: 5),
              t0.add(const Duration(seconds: 10))),
          isFalse);
      expect(
          w.allow(const Duration(seconds: 5),
              t0.add(const Duration(seconds: 61))),
          isTrue);
    });
  });

  group('sanitizeSpawnArgs', () {
    test('strips URL query, redacts paths and tokens', () {
      final out = sanitizeSpawnArgs([
        'url.dll,FileProtocolHandler',
        'https://github.com/x/y/issues/new?body=secretlog',
        r'C:\Users\someone\app\log.txt',
        'ghp_abc123XYZ',
      ]);
      expect(out, contains('https://github.com/x/y/issues/new'));
      expect(out, isNot(contains('secretlog')));
      expect(out, isNot(contains('someone')));
      expect(out, isNot(contains('ghp_abc123XYZ')));
    });
    test('empty args and long args', () {
      expect(sanitizeSpawnArgs([]), '(none)');
      expect(sanitizeSpawnArgs(['x' * 500]).length,
          lessThanOrEqualTo(120));
    });
  });

  group('instrumentation helpers', () {
    test('shortFingerprint trims the digest', () {
      expect(
          shortFingerprint(
              'App-Setup-1.0.exe|12345|2026-12-27T00:00:00Z|sha256:abcdef0123456789'),
          'fp=abcdef012345 size=12345');
      expect(shortFingerprint(''), 'fp=none');
    });

    test('errorCodeOf carries type and OS code', () {
      final e = FileSystemException(
          'nope', 'x', const OSError('denied', 5));
      expect(errorCodeOf(e), contains('os_error=5'));
      expect(errorCodeOf(StateError('x')), contains('StateError'));
    });

    test('classifyOsError names Defender outcomes', () {
      expect(classifyOsError(226), contains('quarantined'));
      expect(classifyOsError(225), contains('antivirus'));
      expect(classifyOsError(1223), contains('uac-cancelled'));
      expect(classifyOsError(5), contains('block suspected'));
      expect(classifyOsError(2), contains('quarantine-suspected'));
      expect(classifyOsError(null), 'other');
    });

    test('diagnostics export is timestamped, sanitized, pruned',
        () async {
      final dir =
          await Directory.systemTemp.createTemp('diag-export-');
      addTearDown(() => dir.delete(recursive: true));
      final file = writeDiagnosticsExport(
        dir: dir,
        appName: 'FileNamerAI',
        version: '1.4.13',
        reason: 'test export',
        logText: 'hello C:\\Users\\someone\\secret.txt',
        now: DateTime(2026, 12, 28, 23, 0, 0),
      );
      expect(file, isNotNull);
      expect(file!.path, contains(
          'FileNamerAI-diagnostics-20261228-230000.log'));
      final text = await file.readAsString();
      expect(text, contains('reason: test export'));
      expect(text, contains('version: 1.4.13'));
      expect(text, isNot(contains('someone')));
    });
  });

  group('repeat throttle and helpers', () {
    test('identical repeats within 60s are suppressed with a summary',
        () async {
      final dir = await Directory.systemTemp.createTemp('diag-throttle-');
      addTearDown(() => dir.delete(recursive: true));
      final log = DiagnosticsLog()
        ..init(File('${dir.path}/diag.log'), loggingEnabled: true);
      final t0 = DateTime(2026, 12, 28, 12);
      log.log('same error', now: t0);
      log.log('same error', now: t0.add(const Duration(seconds: 5)));
      log.log('same error', now: t0.add(const Duration(seconds: 9)));
      log.log('different', now: t0.add(const Duration(seconds: 10)));
      log.flush();
      final text = log.readAll();
      expect('same error'.allMatches(text), hasLength(1));
      expect(text, contains('repeated 2 more time(s)'));
      expect(text, contains('different'));
    });

    test('arch and age labels', () {
      expect(archFromDartVersion('3.5.0 on windows_x64'), 'x64');
      expect(archFromDartVersion('3.5.0 on macos_arm64'), 'arm64');
      expect(archFromDartVersion('nope'), 'unknown');
      final now = DateTime(2026, 12, 28, 12);
      expect(ageLabel(null, now), 'unknown');
      expect(ageLabel(now.subtract(const Duration(seconds: 45)), now), '45s');
      expect(ageLabel(now.subtract(const Duration(minutes: 12)), now), '12m');
    });

    test('pruneCrashLogs keeps newest 10, leaves other files', () async {
      final dir = await Directory.systemTemp.createTemp('diag-prune-');
      addTearDown(() => dir.delete(recursive: true));
      for (var i = 0; i < 13; i++) {
        final f = File('${dir.path}/App-crash-20261228-1200${i.toString().padLeft(2, '0')}.log');
        f.writeAsStringSync('x');
        f.setLastModifiedSync(DateTime(2026, 12, 28, 12, i));
      }
      File('${dir.path}/keep-me.txt').writeAsStringSync('x');
      expect(pruneCrashLogs(dir, 'App-crash-'), 3);
      final left = dir.listSync().whereType<File>().toList();
      expect(left.where((f) => f.path.contains('App-crash-')), hasLength(10));
      expect(File('${dir.path}/keep-me.txt').existsSync(), isTrue);
      expect(
          File('${dir.path}/App-crash-20261228-120012.log').existsSync(),
          isTrue);
      expect(
          File('${dir.path}/App-crash-20261228-120000.log').existsSync(),
          isFalse);
    });
  });

  test('action names sanitize to slugs', () {
    expect(sanitizeActionName('Check for updates!'),
        'check-for-updates');
    expect(sanitizeActionName(r'C:\Users\x\file.pdf'),
        'c-users-x-file-pdf');
    expect(sanitizeActionName(''), 'unknown');
    expect(sanitizeActionName('---'), 'unknown');
  });

  test('action throttle suppresses rapid repeats only', () {
    final t = ActionLogThrottle();
    final now = DateTime(2026, 12, 28, 17);
    expect(t.allow('nav:settings', now), isTrue);
    expect(
        t.allow('nav:settings',
            now.add(const Duration(milliseconds: 500))),
        isFalse);
    expect(t.suppressed, 1);
    expect(
        t.allow('nav:about',
            now.add(const Duration(milliseconds: 600))),
        isTrue);
    expect(
        t.allow('nav:about', now.add(const Duration(seconds: 5))),
        isTrue);
  });
}
