import 'dart:io';
import 'package:path/path.dart' as p;

/// Result of symbolizing an obfuscated Flutter release stack trace.
class SymbolizationResult {
  final String trace;
  final bool wasSymbolicated;
  final String? symbolsFileUsed;
  final String? message;

  const SymbolizationResult({
    required this.trace,
    required this.wasSymbolicated,
    this.symbolsFileUsed,
    this.message,
  });
}

typedef SymbolizeProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

/// De-obfuscates Flutter release stack traces using `flutter symbolize` and
/// a `.symbols` debug-info file generated via `--split-debug-info`.
class TraceSymbolizer {
  /// Heuristic check for obfuscated AOT / DWARF release stack traces.
  static bool isObfuscated(String rawTrace) {
    final lower = rawTrace.toLowerCase();
    return lower.contains('pc 0x') ||
        lower.contains('build_id:') ||
        lower.contains('isolate_dso_base') ||
        RegExp(r'#\d+\s+abs\s+[0-9a-f]+').hasMatch(lower) ||
        RegExp(r'#\d+\s+virt\s+[0-9a-f]+').hasMatch(lower);
  }

  /// Resolves [symbolsPath] whether it points directly to a `.symbols` file
  /// or to a directory containing `.symbols` files (e.g. `build/symbols/`).
  static String? resolveSymbolsFile(String? symbolsPath) {
    if (symbolsPath == null || symbolsPath.trim().isEmpty) return null;
    final clean = symbolsPath.trim();

    final file = File(clean);
    if (file.existsSync()) return file.path;

    final dir = Directory(clean);
    if (dir.existsSync()) {
      final matches = dir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.symbols'))
          .toList();
      if (matches.isNotEmpty) {
        // Prefer arm64 Android/iOS symbols if multiple architectures exist
        matches.sort((a, b) {
          final aArm64 = a.path.contains('arm64') ? 0 : 1;
          final bArm64 = b.path.contains('arm64') ? 0 : 1;
          return aArm64.compareTo(bArm64);
        });
        return matches.first.path;
      }
    }
    return null;
  }

  /// Symbolicates [rawTrace] using `flutter symbolize -i <trace> -d <symbols>`.
  /// Falls back gracefully to [rawTrace] if [symbolsPath] is missing or fails.
  static Future<SymbolizationResult> symbolize({
    required String rawTrace,
    String? symbolsPath,
    String flutterExecutable = 'flutter',
    SymbolizeProcessRunner? processRunner,
  }) async {
    final resolvedSymbols = resolveSymbolsFile(symbolsPath);
    if (resolvedSymbols == null) {
      return SymbolizationResult(
        trace: rawTrace,
        wasSymbolicated: false,
        message: symbolsPath == null || symbolsPath.trim().isEmpty
            ? null
            : 'Symbols file not found at "$symbolsPath"; using raw trace.',
      );
    }

    final runner = processRunner ??
        (exe, args) => Process.run(exe, args, runInShell: true);

    final tempDir = Directory.systemTemp.createTempSync('crashpilot_sym_');
    try {
      final inputFile = File(p.join(tempDir.path, 'obfuscated_trace.txt'));
      inputFile.writeAsStringSync(rawTrace);

      final result = await runner(
        flutterExecutable,
        ['symbolize', '-i', inputFile.path, '-d', resolvedSymbols],
      );

      final out = result.stdout.toString().trim();
      if (result.exitCode == 0 && out.isNotEmpty) {
        return SymbolizationResult(
          trace: out,
          wasSymbolicated: true,
          symbolsFileUsed: resolvedSymbols,
          message: 'Symbolicated obfuscated trace using $resolvedSymbols',
        );
      }

      return SymbolizationResult(
        trace: rawTrace,
        wasSymbolicated: false,
        symbolsFileUsed: resolvedSymbols,
        message:
            'flutter symbolize exited with ${result.exitCode}: ${result.stderr}',
      );
    } catch (e) {
      return SymbolizationResult(
        trace: rawTrace,
        wasSymbolicated: false,
        symbolsFileUsed: resolvedSymbols,
        message: 'Symbolization failed ($e); using raw trace.',
      );
    } finally {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  }
}
