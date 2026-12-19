import 'dart:io';
import 'package:crash_pilot/crash_pilot.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('TraceSymbolizer (Obfuscated Release Trace Support)', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('crashpilot_sym_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('detects obfuscated release stack traces accurately', () {
      const obfuscated = '''
Null check operator used on a null value
build_id: 'abc123'
#00 abs 0000007a1b2c3d40 virt 0000000000123456 _kDartIsolateSnapshotInstructions+0x123
''';
      const plain = '''
Null check operator used on a null value
#0      _ChatScreenState._scrollToBottom (package:my_app/chat_screen.dart:19:13)
''';

      expect(TraceSymbolizer.isObfuscated(obfuscated), isTrue);
      expect(TraceSymbolizer.isObfuscated(plain), isFalse);
    });

    test('resolves arm64 .symbols file from a directory', () {
      final symDir = Directory(p.join(tempDir.path, 'symbols'))..createSync();
      File(p.join(symDir.path, 'app.android-arm.symbols'))
          .writeAsStringSync('x');
      final arm64 = File(p.join(symDir.path, 'app.android-arm64.symbols'))
        ..writeAsStringSync('y');

      final resolved = TraceSymbolizer.resolveSymbolsFile(symDir.path);
      expect(resolved, equals(arm64.path));
    });

    test('runs flutter symbolize and returns de-obfuscated trace', () async {
      final symFile = File(p.join(tempDir.path, 'app.android-arm64.symbols'))
        ..writeAsStringSync('dummy-dwarf');

      String? capturedExe;
      List<String>? capturedArgs;

      const obfuscatedTrace = '''
Null check operator used on a null value
#00 abs 0000007a1b2c3d40 _kDartIsolateSnapshotInstructions+0x123
''';

      const symbolicatedOutput = '''
Null check operator used on a null value
#0      OrderModel.fromJson (package:crash_pilot_demo/feature/orders/model/order_model.dart:25:43)
''';

      final res = await TraceSymbolizer.symbolize(
        rawTrace: obfuscatedTrace,
        symbolsPath: symFile.path,
        processRunner: (exe, args) async {
          capturedExe = exe;
          capturedArgs = args;
          return ProcessResult(0, 0, symbolicatedOutput, '');
        },
      );

      expect(res.wasSymbolicated, isTrue);
      expect(capturedExe, equals('flutter'));
      expect(capturedArgs, containsAll(['symbolize', '-d', symFile.path]));

      final parsed = StackTraceParser.parse(rawException: res.trace);
      expect(parsed.culpritFile,
          equals('lib/feature/orders/model/order_model.dart'));
      expect(parsed.lineNumber, equals(25));
    });

    test('falls back gracefully when symbols file does not exist', () async {
      const trace = 'Null check operator used on a null value';
      final res = await TraceSymbolizer.symbolize(
        rawTrace: trace,
        symbolsPath: p.join(tempDir.path, 'missing.symbols'),
      );
      expect(res.wasSymbolicated, isFalse);
      expect(res.trace, equals(trace));
      expect(res.message, contains('Symbols file not found'));
    });
  });
}
