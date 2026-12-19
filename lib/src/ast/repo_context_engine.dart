import 'dart:io';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:path/path.dart' as p;

import '../models/crash_report.dart';
import 'ast_context.dart';
import 'dart_ast_analyzer.dart';

/// Builds a repo-wide call-chain & import dependency graph around a crash site
/// (e.g. UI Screen -> BLoC/Cubit -> Repository/Service -> Data Model).
class RepoContextEngine {
  static const int defaultMaxRelatedFiles = 4;
  static const int defaultMaxLinesPerFile = 90;

  /// Enriches [primaryAst] with related files discovered from [crash.stackFrames]
  /// and local Dart `import` directives.
  static AstContext buildContext({
    required CrashReport crash,
    required AstContext primaryAst,
    String? workspaceRoot,
    int maxRelatedFiles = defaultMaxRelatedFiles,
  }) {
    final root = (workspaceRoot != null && workspaceRoot.isNotEmpty)
        ? workspaceRoot
        : Directory.current.path;

    final related = <RelatedFileContext>[];
    final seenFiles = <String>{_normalize(primaryAst.filePath)};
    final filesToInspectImports = <String>[primaryAst.filePath];

    // Phase 1: Walk user-code stack frames (call chain: Model <- Repo <- BLoC <- UI)
    for (final frame in crash.stackFrames) {
      if (related.length >= maxRelatedFiles) break;
      if (!frame.isUserCode || frame.filePath.isEmpty) continue;

      final norm = _normalize(frame.filePath);
      if (seenFiles.contains(norm)) continue;

      final file = _resolveFile(norm, root);
      if (file == null) continue;

      seenFiles.add(norm);
      filesToInspectImports.add(norm);

      final callerAst = DartAstAnalyzer.analyzeFile(
        filePath: norm,
        line: frame.lineNumber > 0 ? frame.lineNumber : 1,
        column: frame.columnNumber > 0 ? frame.columnNumber : 1,
        workspaceRoot: root,
      );

      final memberLabel = [
        if (callerAst.enclosingClass != null) callerAst.enclosingClass,
        if (callerAst.enclosingMethod != null) callerAst.enclosingMethod,
      ].join('.');

      final snippet = callerAst.methodSource.trim().isNotEmpty
          ? _truncate(callerAst.methodSource, defaultMaxLinesPerFile)
          : _truncate(file.readAsStringSync(), defaultMaxLinesPerFile);

      related.add(
        RelatedFileContext(
          filePath: norm,
          relation: 'stack_frame_caller (#${frame.frameNumber})',
          member: memberLabel.isNotEmpty ? memberLabel : frame.member,
          lineNumber: frame.lineNumber,
          snippet: snippet,
        ),
      );
    }

    // Phase 2: Traverse local Dart imports from the culprit & caller files
    final appPackageName = _readPackageName(root);
    for (final sourcePath in filesToInspectImports) {
      if (related.length >= maxRelatedFiles) break;
      final sourceFile = _resolveFile(sourcePath, root);
      if (sourceFile == null) continue;

      final importedPaths = _extractLocalImports(
        source: sourceFile.readAsStringSync(),
        sourceFilePath: sourcePath,
        appPackageName: appPackageName,
        root: root,
      );

      // Prioritize data models, repositories, services, and state managers
      importedPaths
          .sort((a, b) => _layerPriority(b).compareTo(_layerPriority(a)));

      for (final impPath in importedPaths) {
        if (related.length >= maxRelatedFiles) break;
        final norm = _normalize(impPath);
        if (seenFiles.contains(norm)) continue;

        final impFile = _resolveFile(norm, root);
        if (impFile == null) continue;

        seenFiles.add(norm);
        related.add(
          RelatedFileContext(
            filePath: norm,
            relation: 'imported_dependency (from ${p.basename(sourcePath)})',
            snippet:
                _truncate(impFile.readAsStringSync(), defaultMaxLinesPerFile),
          ),
        );
      }
    }

    return primaryAst.copyWith(relatedFiles: related);
  }

  static List<String> _extractLocalImports({
    required String source,
    required String sourceFilePath,
    required String? appPackageName,
    required String root,
  }) {
    final result = <String>[];
    try {
      final parsed = parseString(content: source, throwIfDiagnostics: false);
      for (final directive in parsed.unit.directives) {
        if (directive is! ImportDirective) continue;
        final uri = directive.uri.stringValue;
        if (uri == null || uri.isEmpty) continue;
        if (uri.startsWith('dart:')) continue;

        if (uri.startsWith('package:')) {
          final withoutPkg = uri.substring('package:'.length);
          final slashIdx = withoutPkg.indexOf('/');
          if (slashIdx == -1) continue;
          final pkg = withoutPkg.substring(0, slashIdx);
          final rest = withoutPkg.substring(slashIdx + 1);

          // Only follow imports belonging to this app or resolved under lib/
          if (appPackageName != null && pkg != appPackageName) {
            continue;
          }
          final candidate = 'lib/$rest';
          if (_resolveFile(candidate, root) != null) {
            result.add(candidate);
          }
        } else {
          final baseDir = p.posix.dirname(_normalize(sourceFilePath));
          final joined = p.posix.normalize(p.posix.join(baseDir, uri));
          if (_resolveFile(joined, root) != null) {
            result.add(joined);
          }
        }
      }
    } catch (_) {}
    return result;
  }

  static int _layerPriority(String path) {
    final lower = path.toLowerCase();
    if (lower.contains('model') ||
        lower.contains('entity') ||
        lower.contains('dto')) {
      return 40;
    }
    if (lower.contains('repo') ||
        lower.contains('service') ||
        lower.contains('api') ||
        lower.contains('client')) {
      return 30;
    }
    if (lower.contains('bloc') ||
        lower.contains('cubit') ||
        lower.contains('provider') ||
        lower.contains('controller')) {
      return 20;
    }
    return 10;
  }

  static String? _readPackageName(String root) {
    try {
      final pubspec = File(p.join(root, 'pubspec.yaml'));
      if (!pubspec.existsSync()) return null;
      for (final line in pubspec.readAsLinesSync()) {
        final trimmed = line.trim();
        if (trimmed.startsWith('name:')) {
          return trimmed
              .substring(5)
              .trim()
              .replaceAll('"', '')
              .replaceAll("'", '');
        }
      }
    } catch (_) {}
    return null;
  }

  static File? _resolveFile(String filePath, String root) {
    final clean = _normalize(filePath);
    final f = File(p.isAbsolute(clean) ? clean : p.join(root, clean));
    return f.existsSync() ? f : null;
  }

  static String _normalize(String path) => path.replaceAll('\\', '/');

  static String _truncate(String content, int maxLines) {
    final lines = content.split('\n');
    if (lines.length <= maxLines) return content;
    return '${lines.take(maxLines).join('\n')}\n// ... (truncated ${lines.length - maxLines} lines)';
  }
}
