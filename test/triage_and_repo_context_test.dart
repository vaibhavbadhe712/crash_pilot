import 'dart:convert';
import 'dart:io';
import 'package:crash_pilot/crash_pilot.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('RepoContextEngine (Full-Repo Call-Chain Graph)', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('crashpilot_repo_ctx_');
      File(p.join(tempDir.path, 'pubspec.yaml'))
          .writeAsStringSync('name: demo_app\n');

      Directory(p.join(tempDir.path, 'lib', 'models'))
          .createSync(recursive: true);
      Directory(p.join(tempDir.path, 'lib', 'repositories'))
          .createSync(recursive: true);
      Directory(p.join(tempDir.path, 'lib', 'ui')).createSync(recursive: true);

      File(p.join(tempDir.path, 'lib', 'models', 'user_model.dart'))
          .writeAsStringSync('''
class UserModel {
  final String avatarUrl;
  UserModel({required this.avatarUrl});

  factory UserModel.fromJson(Map<String, dynamic> json) {
    return UserModel(
      avatarUrl: json['avatar_url'] as String,
    );
  }
}
''');

      File(p.join(tempDir.path, 'lib', 'repositories', 'user_repository.dart'))
          .writeAsStringSync('''
import 'package:demo_app/models/user_model.dart';

class UserRepository {
  UserModel parseUser(Map<String, dynamic> payload) {
    return UserModel.fromJson(payload);
  }
}
''');

      File(p.join(tempDir.path, 'lib', 'ui', 'profile_screen.dart'))
          .writeAsStringSync('''
import 'package:demo_app/repositories/user_repository.dart';

class ProfileScreen {
  void load(Map<String, dynamic> apiPayload) {
    final repo = UserRepository();
    repo.parseUser(apiPayload);
  }
}
''');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('extracts call-chain frames and imported dependencies', () {
      const rawTrace = '''
type 'Null' is not a subtype of type 'String' in type cast
#0      new UserModel.fromJson (package:demo_app/models/user_model.dart:7:36)
#1      UserRepository.parseUser (package:demo_app/repositories/user_repository.dart:5:22)
#2      ProfileScreen.load (package:demo_app/ui/profile_screen.dart:6:10)
''';
      final crash = StackTraceParser.parse(rawException: rawTrace);
      final primaryAst = DartAstAnalyzer.analyzeFile(
        filePath: crash.culpritFile,
        line: crash.lineNumber,
        column: crash.columnNumber,
        workspaceRoot: tempDir.path,
      );

      final enriched = RepoContextEngine.buildContext(
        crash: crash,
        primaryAst: primaryAst,
        workspaceRoot: tempDir.path,
      );

      final relatedPaths =
          enriched.relatedFiles.map((f) => f.filePath).toList();
      expect(relatedPaths, contains('lib/repositories/user_repository.dart'));
      expect(relatedPaths, contains('lib/ui/profile_screen.dart'));
    });
  });

  group('IssueClassifier (Backend vs Frontend Triage)', () {
    test('classifies fromJson null cast on json field as backend issue', () {
      const rawTrace = '''
type 'Null' is not a subtype of type 'String' in type cast
#0      new UserModel.fromJson (package:demo_app/models/user_model.dart:7:36)
''';
      final crash = StackTraceParser.parse(rawException: rawTrace);
      final ast = DartAstAnalyzer.analyzeSource(
        source: '''
class UserModel {
  final String avatarUrl;
  UserModel({required this.avatarUrl});
  factory UserModel.fromJson(Map<String, dynamic> json) {
    return UserModel(
      avatarUrl: json['avatar_url'] as String,
    );
  }
}
''',
        filePath: 'lib/models/user_model.dart',
        line: 6,
      );

      final triage = IssueClassifier.classify(crash: crash, astContext: ast);
      expect(triage.origin, equals(IssueOrigin.backend));
      expect(triage.isBackendIssue, isTrue);
      expect(triage.suspectedEndpointOrField, contains('avatar_url'));
    });

    test('classifies HTTP 500 server error as backend issue', () {
      const rawTrace = '''
FormatException: Unexpected character (at character 1)
500 Internal Server Error at https://api.example.com/api/v1/profile
#0      UserRepository.fetchProfile (package:demo_app/repositories/user_repository.dart:14:5)
''';
      final crash = StackTraceParser.parse(rawException: rawTrace);
      final ast = DartAstAnalyzer.analyzeSource(
        source: '''
class UserRepository {
  void fetchProfile() {
    // jsonDecode(response.body)
  }
}
''',
        filePath: 'lib/repositories/user_repository.dart',
        line: 3,
      );

      final triage = IssueClassifier.classify(crash: crash, astContext: ast);
      expect(triage.origin, equals(IssueOrigin.backend));
      expect(triage.signals, contains('server_5xx_error'));
    });

    test('classifies UI scroll controller null check as frontend issue', () {
      const rawTrace = '''
Null check operator used on a null value
#0      _ChatScreenState._scrollToBottom (package:demo_app/features/chat/chat_screen.dart:19:13)
''';
      final crash = StackTraceParser.parse(rawException: rawTrace);
      final ast = DartAstAnalyzer.analyzeSource(
        source: '''
class _ChatScreenState {
  void _scrollToBottom() {
    ScrollPosition? position;
    position!.animateTo(0);
  }
}
''',
        filePath: 'lib/features/chat/chat_screen.dart',
        line: 4,
      );

      final triage = IssueClassifier.classify(crash: crash, astContext: ast);
      expect(triage.origin, equals(IssueOrigin.frontend));
      expect(triage.isBackendIssue, isFalse);
    });
  });

  group('GithubDispatcher Backend Issue Ticket', () {
    test('posts GitHub Issue when backend bug is detected', () async {
      String? capturedUri;
      Map<String, dynamic>? capturedBody;

      final mockClient = MockClient((request) async {
        capturedUri = request.url.toString();
        capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'html_url':
                'https://github.com/vaibhavbadhe712/crash_pilot_demo/issues/1',
            'number': 1,
          }),
          201,
        );
      });

      final dispatcher = GithubDispatcher(
        config: const CrashPilotConfig(
          githubToken: 'test-token',
          githubRepo: 'vaibhavbadhe712/crash_pilot_demo',
        ),
        client: mockClient,
      );

      final validCrash = CrashReport(
        id: 'cp_test_1',
        exceptionType: "type 'Null' is not a subtype of type 'String'",
        exceptionMessage: 'null avatar_url',
        culpritFile: 'lib/models/user_model.dart',
        lineNumber: 7,
        columnNumber: 36,
        culpritMember: 'UserModel.fromJson',
        stackFrames: const [],
        rawStackTrace: '',
        timestamp: DateTime(2026, 12, 2),
      );

      const ast = AstContext(
        filePath: 'lib/models/user_model.dart',
        targetLine: 7,
        targetColumn: 36,
        targetLineSource: "avatarUrl: json['avatar_url'] as String,",
        nodeType: 'AsExpression',
        methodSource: '',
        methodStartLine: 1,
        methodEndLine: 10,
      );

      const triage = TriageClassification(
        origin: IssueOrigin.backend,
        confidence: 0.9,
        reason: "API returned null for required field 'avatar_url'.",
        suspectedEndpointOrField: "field 'avatar_url'",
        signals: ['json_payload_null_or_type_mismatch'],
      );

      final result = await dispatcher.createBackendIssue(
        crash: validCrash,
        astContext: ast,
        triage: triage,
      );

      expect(result.issueCreated, isTrue);
      expect(result.issueNumber, equals(1));
      expect(
        capturedUri,
        equals(
            'https://api.github.com/repos/vaibhavbadhe712/crash_pilot_demo/issues'),
      );
      expect(capturedBody?['title'], startsWith('[Backend Bug]'));
      expect(capturedBody?['labels'], contains('backend-issue'));
    });
  });
}
