import '../ast/ast_context.dart';
import '../models/crash_report.dart';

/// Describes a detected high-risk / protected path where automated code
/// patching should be skipped in favor of human-traced advisory diagnostics.
class HighRiskMatch {
  final String category;
  final String matchedPattern;
  final String reason;

  const HighRiskMatch({
    required this.category,
    required this.matchedPattern,
    required this.reason,
  });
}

/// Guards security-critical, offline-sync, and local DB migration paths
/// against automated code modifications (advisory issue-only mode).
class HighRiskPathGuard {
  static const _securityPatterns = [
    'permission',
    'rbac',
    'access_control',
    'auth_guard',
    'role_check',
    'delete_account',
    'purge_data',
    'wipe_data',
  ];

  static const _syncPatterns = [
    'offline_sync',
    'sync_conflict',
    'conflict_resolution',
    'idempotency',
    'sync_queue',
    'merge_conflict',
  ];

  static const _migrationPatterns = [
    'migration',
    'schema_upgrade',
    'onupgrade',
    'ondowngrade',
    'db_upgrade',
    'database_helper',
    'drift_migration',
    'isar_schema',
    'hive_box',
  ];

  /// Inspects [crash] (including its full call-stack frames) and [astContext]
  /// for custom [protectedPaths] or built-in high-risk categories
  /// (Auth/Permissions, Offline Sync, Local DB Migrations).
  static HighRiskMatch? inspect({
    required CrashReport crash,
    required AstContext astContext,
    List<String> protectedPaths = const [],
    bool enableDefaultGuard = true,
  }) {
    final normalizedFile =
        crash.culpritFile.replaceAll('\\', '/').toLowerCase();
    final memberLower =
        '${astContext.enclosingClass ?? ''} ${astContext.enclosingMethod ?? crash.culpritMember}'
            .toLowerCase();
    final framePaths = crash.stackFrames
        .map((f) => f.filePath.replaceAll('\\', '/').toLowerCase())
        .where((p) => p.isNotEmpty)
        .toList();
    final frameTargets = crash.stackFrames
        .map((f) => '${f.filePath.replaceAll('\\', '/')} ${f.member}')
        .join(' ')
        .toLowerCase();
    final searchTarget = '$normalizedFile $memberLower $frameTargets';

    // 1. User-configured protected_paths always take highest precedence
    for (final rawPattern in protectedPaths) {
      final clean = rawPattern.trim().toLowerCase().replaceAll('\\', '/');
      if (clean.isEmpty) continue;
      final matched = _matchesGlobOrSubstring(normalizedFile, clean) ||
          framePaths.any((fp) => _matchesGlobOrSubstring(fp, clean));
      if (matched) {
        return HighRiskMatch(
          category: 'Protected Path',
          matchedPattern: rawPattern,
          reason:
              'File "${crash.culpritFile}" (or its call stack) matches configured protected_paths ("$rawPattern"). '
              'Automated patching is disabled; routed for human trace.',
        );
      }
    }

    if (!enableDefaultGuard) return null;

    // 2. Security / Permission / Destructive Delete checks
    for (final pattern in _securityPatterns) {
      if (searchTarget.contains(pattern)) {
        return HighRiskMatch(
          category: 'Security & Permissions',
          matchedPattern: pattern,
          reason:
              'Crash occurred in a security/permission or destructive-action path ("$pattern"). '
              'Fail-closed policy requires human review instead of automated fallback patching.',
        );
      }
    }

    // 3. Offline Sync & Conflict Resolution
    for (final pattern in _syncPatterns) {
      if (searchTarget.contains(pattern)) {
        return HighRiskMatch(
          category: 'Offline Sync & Conflict Resolution',
          matchedPattern: pattern,
          reason: 'Crash occurred in offline sync/conflict logic ("$pattern"). '
              'Automated fixes risk duplicate operations or overwriting newer server state.',
        );
      }
    }

    // 4. Local Database / Schema Migration
    for (final pattern in _migrationPatterns) {
      if (searchTarget.contains(pattern)) {
        return HighRiskMatch(
          category: 'Local Data Migration',
          matchedPattern: pattern,
          reason:
              'Crash occurred in local storage/schema migration ("$pattern"). '
              'Automated fallbacks risk silent user data loss on upgrade.',
        );
      }
    }

    return null;
  }

  static bool _matchesGlobOrSubstring(String filePath, String pattern) {
    final regexStr = RegExp.escape(pattern)
        .replaceAll(r'\*\*', '.*')
        .replaceAll(r'\*', '[^/]*');
    if (pattern.contains('*')) {
      return RegExp(regexStr).hasMatch(filePath);
    }
    return filePath.contains(pattern);
  }
}
