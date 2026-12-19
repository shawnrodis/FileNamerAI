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

    test('readAll flushes the buffer first', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      log.log('buffered line');
      expect(log.readAll(), contains('buffered line'));
    });
  });
}
