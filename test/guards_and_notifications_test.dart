import 'dart:convert';
import 'dart:io';
import 'package:crash_pilot/crash_pilot.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _TrackingAiProvider implements AiProvider {
  int calls = 0;

  @override
  Future<PatchResult> generatePatch({
    required CrashReport crash,
    required AstContext astContext,
  }) async {
    calls++;
    return PatchResult(
      explanation: 'test',
      culpritFile: crash.culpritFile,
      originalSnippet: 'a',
      replacementSnippet: 'b',
      regressionTestCode: '',
      regressionTestPath: 'test/x_test.dart',
    );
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
  group('NotificationDispatcher (Slack, Discord, MS Teams)', () {
    test('sends formatted payloads to all configured webhooks', () async {
      final postedUrls = <String>[];
      final postedBodies = <Map<String, dynamic>>[];

      final mockClient = MockClient((req) async {
        postedUrls.add(req.url.toString());
        postedBodies.add(jsonDecode(req.body) as Map<String, dynamic>);
        return http.Response('ok', 200);
      });

      final notifier = NotificationDispatcher(
        config: const CrashPilotConfig(
          slackWebhookUrl: 'https://hooks.slack.com/services/T/B/X',
          discordWebhookUrl: 'https://discord.com/api/webhooks/1/2',
          teamsWebhookUrl: 'https://outlook.office.com/webhook/abc',
        ),
        client: mockClient,
      );

      final crash = CrashReport(
        id: 'cp_notif_1',
        exceptionType: "type 'Null' is not a subtype of type 'String'",
        exceptionMessage: 'null avatar_url',
        culpritFile: 'lib/models/user_model.dart',
        lineNumber: 16,
        columnNumber: 10,
        culpritMember: 'UserModel.fromJson',
        stackFrames: const [],
        rawStackTrace: '',
        timestamp: DateTime(2026, 12, 2),
      );

      const triage = TriageClassification(
        origin: IssueOrigin.backend,
        confidence: 0.9,
        reason: 'Missing avatar_url from API',
        suspectedEndpointOrField: "field 'avatar_url'",
      );

      const dispatch = DispatchResult(
        prCreated: true,
        prUrl: 'https://github.com/org/repo/pull/3',
        issueCreated: true,
        issueUrl: 'https://github.com/org/repo/issues/4',
      );

      final logs = await notifier.notifyAll(
        crash: crash,
        triage: triage,
        dispatchResult: dispatch,
      );

      expect(logs.length, equals(3));
      expect(postedUrls, hasLength(3));
      // Slack
      expect(postedBodies[0]['text'], contains('Backend API / Payload Issue'));
      // Discord
      expect((postedBodies[1]['embeds'] as List).first['title'],
          contains('Backend Issue'));
      // MS Teams
      expect(postedBodies[2]['@type'], equals('MessageCard'));
      expect(postedBodies[2]['themeColor'], equals('F59E0B'));
    });
  });

  group('Pre-AI Cost & Release Guards in CrashPilotEngine', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('crashpilot_guards_');
      Directory(p.join(tempDir.path, 'lib')).createSync(recursive: true);
      File(p.join(tempDir.path, 'lib', 'user_model.dart')).writeAsStringSync('''
class UserModel {
  factory UserModel.fromJson(Map<String, dynamic> json) {
    return UserModel();
  }
}
''');
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('skips AI synthesis when an open duplicate PR already exists',
        () async {
      final crash = CrashReport(
        id: 'cp_dup_1',
        exceptionType: 'Null check operator used on a null value',
        exceptionMessage: '',
        culpritFile: 'lib/user_model.dart',
        lineNumber: 3,
        columnNumber: 5,
        culpritMember: 'UserModel.fromJson',
        stackFrames: const [],
        rawStackTrace: '',
        timestamp: DateTime(2026, 12, 2),
      );

      final fp = GithubDispatcher.computeFingerprint(crash);
      final mockClient = MockClient((req) async {
        if (req.url.path.endsWith('/pulls')) {
          return http.Response(
            jsonEncode([
              {
                'number': 99,
                'html_url': 'https://github.com/org/repo/pull/99',
                'title': 'fix(auto): resolve something',
                'body': 'Report\n<!-- crashpilot-fp:$fp -->',
              }
            ]),
            200,
          );
        }
        return http.Response('[]', 200);
      });

      const cfg = CrashPilotConfig(
        githubToken: 'tok',
        githubRepo: 'org/repo',
        maxPrsPerDay: 3,
      );
      final trackingAi = _TrackingAiProvider();
      final engine = CrashPilotEngine(
        config: cfg,
        workspaceRoot: tempDir.path,
        customAiProvider: trackingAi,
        customGithubDispatcher:
            GithubDispatcher(config: cfg, client: mockClient),
      );

      final result = await engine.heal(crash);
      expect(result.success, isTrue);
      expect(result.skippedReason, equals('duplicate'));
      expect(trackingAi.calls, equals(0));
    });

    test('skips AI synthesis when 24h daily PR rate limit is reached',
        () async {
      final now = DateTime.now().toUtc();
      final mockClient = MockClient((req) async {
        if (req.url.path.endsWith('/pulls') &&
            req.url.queryParameters['state'] == 'all') {
          return http.Response(
            jsonEncode([
              {
                'number': 1,
                'created_at':
                    now.subtract(const Duration(hours: 1)).toIso8601String(),
                'head': {'ref': 'crashpilot/fix-1'},
                'title': 'fix(auto): 1',
              },
              {
                'number': 2,
                'created_at':
                    now.subtract(const Duration(hours: 2)).toIso8601String(),
                'head': {'ref': 'crashpilot/fix-2'},
                'title': 'fix(auto): 2',
              },
            ]),
            200,
          );
        }
        return http.Response('[]', 200);
      });

      const cfg = CrashPilotConfig(
        githubToken: 'tok',
        githubRepo: 'org/repo',
        maxPrsPerDay: 2,
      );
      final trackingAi = _TrackingAiProvider();
      final engine = CrashPilotEngine(
        config: cfg,
        workspaceRoot: tempDir.path,
        customAiProvider: trackingAi,
        customGithubDispatcher:
            GithubDispatcher(config: cfg, client: mockClient),
      );

      final crash = CrashReport(
        id: 'cp_rate_1',
        exceptionType: 'RangeError',
        exceptionMessage: 'index out of range',
        culpritFile: 'lib/user_model.dart',
        lineNumber: 3,
        columnNumber: 5,
        culpritMember: 'UserModel.fromJson',
        stackFrames: const [],
        rawStackTrace: '',
        timestamp: now,
      );

      final result = await engine.heal(crash);
      expect(result.success, isTrue);
      expect(result.skippedReason, equals('rate_limit'));
      expect(trackingAi.calls, equals(0));
    });
  });
}
