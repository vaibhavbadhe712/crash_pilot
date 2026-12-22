import 'dart:convert';
import 'dart:io';
import 'package:crash_pilot/crash_pilot.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _NeverCalledAiProvider implements AiProvider {
  int calls = 0;

  @override
  Future<PatchResult> generatePatch({
    required CrashReport crash,
    required AstContext astContext,
  }) async {
    calls++;
    throw StateError('AI must not be called on high-risk protected paths');
  }

  @override
  Future<PatchResult> refinePatch({
    required CrashReport crash,
    required AstContext astContext,
    required PatchResult previousPatch,
    required String failureLogs,
    required int attemptNumber,
  }) async {
    calls++;
    return previousPatch;
  }
}

void main() {
  group('HighRiskPathGuard', () {
    AstContext dummyAst(String file) => AstContext(
          filePath: file,
          targetLine: 10,
          targetColumn: 5,
          targetLineSource: 'final ok = role!;',
          nodeType: 'PostfixExpression',
          methodSource: 'bool checkAccess() => role!;',
          methodStartLine: 8,
          methodEndLine: 12,
        );

    CrashReport dummyCrash(String file, String member) => CrashReport(
          id: 'cp_hr_1',
          exceptionType: 'Null check operator used on a null value',
          exceptionMessage: '',
          culpritFile: file,
          lineNumber: 10,
          columnNumber: 5,
          culpritMember: member,
          stackFrames: const [],
          rawStackTrace: '',
          timestamp: DateTime(2026, 12, 22),
        );

    test(
        'flags security/permission, offline sync, and local DB migration paths',
        () {
      final perm = HighRiskPathGuard.inspect(
        crash: dummyCrash(
          'lib/feature/auth/permission_guard.dart',
          'PermissionGuard.canDelete',
        ),
        astContext: dummyAst('lib/feature/auth/permission_guard.dart'),
      );
      expect(perm?.category, equals('Security & Permissions'));

      final sync = HighRiskPathGuard.inspect(
        crash: dummyCrash(
          'lib/core/sync/offline_sync_service.dart',
          'OfflineSyncService.resolve',
        ),
        astContext: dummyAst('lib/core/sync/offline_sync_service.dart'),
      );
      expect(sync?.category, equals('Offline Sync & Conflict Resolution'));

      final migration = HighRiskPathGuard.inspect(
        crash: dummyCrash(
          'lib/core/db/local_migration_service.dart',
          'LocalMigrationService.onUpgrade',
        ),
        astContext: dummyAst('lib/core/db/local_migration_service.dart'),
      );
      expect(migration?.category, equals('Local Data Migration'));
    });

    test('supports custom protected_paths patterns', () {
      final custom = HighRiskPathGuard.inspect(
        crash: dummyCrash(
          'lib/feature/payments/checkout_cubit.dart',
          'CheckoutCubit.pay',
        ),
        astContext: dummyAst('lib/feature/payments/checkout_cubit.dart'),
        protectedPaths: const ['lib/feature/payments/'],
      );
      expect(custom?.category, equals('Protected Path'));
    });

    test('does NOT block normal OrderModel or ChatScreen files', () {
      expect(
        HighRiskPathGuard.inspect(
          crash: dummyCrash(
            'lib/feature/orders/model/order_model.dart',
            'OrderModel.fromJson',
          ),
          astContext: dummyAst('lib/feature/orders/model/order_model.dart'),
        ),
        isNull,
      );
      expect(
        HighRiskPathGuard.inspect(
          crash: dummyCrash(
            'lib/feature/chat/chat_screen.dart',
            '_ChatScreenState._scrollToBottom',
          ),
          astContext: dummyAst('lib/feature/chat/chat_screen.dart'),
        ),
        isNull,
      );
    });
  });

  group('FailClosedGuard in DomainLogicGuard', () {
    final crash = CrashReport(
      id: 'cp_fc_1',
      exceptionType: 'Null check operator used on a null value',
      exceptionMessage: '',
      culpritFile: 'lib/feature/home/home_cubit.dart',
      lineNumber: 5,
      columnNumber: 5,
      culpritMember: 'HomeCubit.load',
      stackFrames: const [],
      rawStackTrace: '',
      timestamp: DateTime(2026, 12, 22),
    );

    const ast = AstContext(
      filePath: 'lib/feature/home/home_cubit.dart',
      targetLine: 5,
      targetColumn: 5,
      targetLineSource: 'final allowed = flag!;',
      nodeType: 'PostfixExpression',
      methodSource: 'void load() { final allowed = flag!; }',
      methodStartLine: 1,
      methodEndLine: 8,
    );

    test('rejects fail-open ?? true replacement', () {
      const patch = PatchResult(
        explanation: 'Defaulted null flag to true',
        culpritFile: 'lib/feature/home/home_cubit.dart',
        originalSnippet: 'final allowed = flag!;',
        replacementSnippet: 'final allowed = flag ?? true;',
        regressionTestCode: '',
        regressionTestPath: 'test/home_cubit_test.dart',
      );
      final rejection = DomainLogicGuard.validatePatchAndTest(
        crash: crash,
        astContext: ast,
        patch: patch,
      );
      expect(rejection, contains('FailClosedGuard Rejected'));
    });

    test('rejects empty swallowed catch block', () {
      const patch = PatchResult(
        explanation: 'Swallowed error',
        culpritFile: 'lib/feature/home/home_cubit.dart',
        originalSnippet: 'final allowed = flag!;',
        replacementSnippet: 'try { final allowed = flag!; } catch (_) {}',
        regressionTestCode: '',
        regressionTestPath: 'test/home_cubit_test.dart',
      );
      final rejection = DomainLogicGuard.validatePatchAndTest(
        crash: crash,
        astContext: ast,
        patch: patch,
      );
      expect(rejection, contains('FailClosedGuard Rejected'));
    });
  });

  group('CrashPilotEngine Advisory Issue Mode on High-Risk Paths', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('crashpilot_advisory_');
      Directory(p.join(tempDir.path, 'lib', 'feature', 'auth'))
          .createSync(recursive: true);
      File(p.join(
              tempDir.path, 'lib', 'feature', 'auth', 'permission_guard.dart'))
          .writeAsStringSync('''
class PermissionGuard {
  bool canDeleteAccount(String? role) {
    return role!.toLowerCase() == 'admin';
  }
}
''');
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('skips AI and creates advisory GitHub Issue on permission crash',
        () async {
      String? postedUri;
      Map<String, dynamic>? postedBody;

      final mockClient = MockClient((req) async {
        if (req.method == 'POST' && req.url.path.endsWith('/issues')) {
          postedUri = req.url.toString();
          postedBody = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'html_url': 'https://github.com/org/repo/issues/42',
              'number': 42,
            }),
            201,
          );
        }
        return http.Response('[]', 200);
      });

      const cfg = CrashPilotConfig(
        githubToken: 'tok',
        githubRepo: 'org/repo',
      );
      final neverAi = _NeverCalledAiProvider();
      final engine = CrashPilotEngine(
        config: cfg,
        workspaceRoot: tempDir.path,
        customAiProvider: neverAi,
        customGithubDispatcher:
            GithubDispatcher(config: cfg, client: mockClient),
      );

      final crash = CrashReport(
        id: 'cp_perm_1',
        exceptionType: 'Null check operator used on a null value',
        exceptionMessage: '',
        culpritFile: 'lib/feature/auth/permission_guard.dart',
        lineNumber: 3,
        columnNumber: 16,
        culpritMember: 'PermissionGuard.canDeleteAccount',
        stackFrames: const [],
        rawStackTrace: '',
        timestamp: DateTime(2026, 12, 22),
      );

      final result = await engine.heal(crash);
      expect(result.success, isTrue);
      expect(result.skippedReason, equals('high_risk_protected_path'));
      expect(neverAi.calls, equals(0));
      expect(result.githubDispatch?.issueCreated, isTrue);
      expect(result.githubDispatch?.issueNumber, equals(42));
      expect(postedUri, equals('https://api.github.com/repos/org/repo/issues'));
      expect(postedBody?['title'], startsWith('[High-Risk Trace]'));
      expect(postedBody?['labels'], contains('high-risk'));
    });

    test(
        'detects onUpgrade in call stack even when helper method has generic name',
        () {
      const crash = _TestCrashFactory.create;
      final report = crash(
        file: 'lib/core/db/app_db.dart',
        member: 'AppDb._alterUserTable',
        frames: const [
          StackFrame(
            frameNumber: 0,
            member: 'AppDb._alterUserTable',
            uri: 'package:demo/core/db/app_db.dart',
            filePath: 'lib/core/db/app_db.dart',
            lineNumber: 48,
            columnNumber: 12,
            isUserCode: true,
          ),
          StackFrame(
            frameNumber: 1,
            member: 'AppDb.onUpgrade',
            uri: 'package:demo/core/db/app_db.dart',
            filePath: 'lib/core/db/app_db.dart',
            lineNumber: 32,
            columnNumber: 5,
            isUserCode: true,
          ),
        ],
      );
      const ast = AstContext(
        filePath: 'lib/core/db/app_db.dart',
        targetLine: 48,
        targetColumn: 12,
        targetLineSource: 'db.execute(sql!);',
        nodeType: 'PostfixExpression',
        enclosingClass: 'AppDb',
        enclosingMethod: '_alterUserTable',
        methodSource: 'void _alterUserTable(Database db) {}',
        methodStartLine: 45,
        methodEndLine: 52,
      );

      final match = HighRiskPathGuard.inspect(crash: report, astContext: ast);
      expect(match, isNotNull);
      expect(match!.category, equals('Local Data Migration'));
      expect(match.matchedPattern, equals('onupgrade'));

      // Everyday query in the same app_db.dart file should NOT be blocked
      final queryReport = crash(
        file: 'lib/core/db/app_db.dart',
        member: 'AppDb.getOrders',
      );
      const queryAst = AstContext(
        filePath: 'lib/core/db/app_db.dart',
        targetLine: 15,
        targetColumn: 10,
        targetLineSource: 'return rows!;',
        nodeType: 'PostfixExpression',
        enclosingClass: 'AppDb',
        enclosingMethod: 'getOrders',
        methodSource: 'Future<List<Order>> getOrders() async => [];',
        methodStartLine: 12,
        methodEndLine: 18,
      );
      expect(
        HighRiskPathGuard.inspect(crash: queryReport, astContext: queryAst),
        isNull,
      );
    });
  });
}

class _TestCrashFactory {
  static CrashReport create({
    required String file,
    required String member,
    List<StackFrame> frames = const [],
  }) {
    return CrashReport(
      id: 'cp_test',
      exceptionType: 'StateError',
      exceptionMessage: 'Bad state',
      culpritFile: file,
      lineNumber: 10,
      columnNumber: 5,
      culpritMember: member,
      stackFrames: frames,
      rawStackTrace: '',
      timestamp: DateTime(2026, 12, 22),
    );
  }
}
