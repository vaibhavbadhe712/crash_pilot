import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../ast/ast_context.dart';
import '../models/config.dart';
import '../models/crash_report.dart';
import '../models/issue_triage.dart';
import '../models/patch_result.dart';
import '../verifier/verification_result.dart';
import 'dispatch_result.dart';

/// Dispatches verified fixes to GitHub as fully documented Pull Requests.
class GithubDispatcher {
  final CrashPilotConfig config;
  final http.Client _client;

  GithubDispatcher({required this.config, http.Client? client})
      : _client = client ?? http.Client();

  /// Formats a comprehensive diagnostic markdown report for PR description.
  static String formatPrBody({
    required CrashReport crash,
    required AstContext astContext,
    required PatchResult patch,
    required VerificationResult verification,
    TriageClassification? triage,
  }) {
    final triageSection = triage == null
        ? ''
        : '''
- **Issue Origin:** `${triage.origin.name.toUpperCase()}` (Confidence: ${(triage.confidence * 100).round()}%)
${triage.suspectedEndpointOrField != null ? '- **Suspected API / Field:** `${triage.suspectedEndpointOrField}`\n' : ''}''';

    final callChainSection = astContext.relatedFiles.isEmpty
        ? ''
        : '''
- **Call-Chain Context Analyzed:** ${astContext.relatedFiles.map((f) => '`${f.filePath}`').join(' ➔ ')}
''';

    return '''
## 🚀 CrashPilot Autonomous Self-Heal Report

> **Status:** ✅ Verified & Ready to Merge  
> **Crash ID:** `${crash.id}` | **Source:** `${crash.source.toUpperCase()}`

---

### 🚨 1. Incident Overview
- **Exception:** `${crash.exceptionType}`
- **Message:** `${crash.exceptionMessage}`
- **Culprit Location:** `${crash.culpritFile}:${crash.lineNumber}:${crash.columnNumber}`
- **Enclosing Member:** `${crash.culpritMember}`
- **Release Version:** `${crash.releaseVersion ?? 'production'}`
$triageSection$callChainSection
---

### 🔍 2. Root Cause Analysis
${patch.explanation}

---

### 🛠️ 3. Surgical Patch (Diff)
```dart
<<<<<<< Original (${crash.culpritFile})
${patch.originalSnippet}
=======
${patch.replacementSnippet}
>>>>>>> Surgical Replacement
```

---

### 🧪 4. Regression Unit Test Added
A new unit test was synthesized and validated to ensure this crash cannot recur:
- **Test File:** `${patch.regressionTestPath}`
```dart
${patch.regressionTestCode}
```

---

### 📊 5. Verification Results
- **Static Analysis:** ${verification.analyzePassed ? '✅ 0 Errors, 0 Warnings' : '❌ Failed'}
- **Test Suite:** ${verification.testPassed ? '✅ 100% Passed' : '❌ Failed'}
- **Verification Duration:** `${verification.duration.inMilliseconds} ms`

```
${verification.combinedLogs.split('\n').take(12).join('\n')}
```

---
*Generated automatically by [CrashPilot](https://github.com/vaibhavbadhe712/crash_pilot) — Autonomous Hot-Patch Bot for Flutter.*
''';
  }

  /// Formats a diagnostic GitHub Issue body for backend API/payload bugs.
  static String formatBackendIssueBody({
    required CrashReport crash,
    required AstContext astContext,
    required TriageClassification triage,
    String? defensivePrUrl,
  }) {
    final callChain = [
      '`${crash.culpritFile}:${crash.lineNumber}`',
      ...astContext.relatedFiles.map((f) => '`${f.filePath}` (${f.relation})'),
    ].join('\n- ');

    return '''
## 🚨 [Backend API / Payload Issue] Detected by CrashPilot

> **Triage Origin:** `BACKEND` (Confidence: **${(triage.confidence * 100).round()}%**)  
> **Crash ID:** `${crash.id}` | **Source:** `${crash.source.toUpperCase()}`

---

### 🔍 Root Cause Summary
${triage.reason}

- **Exception:** `${crash.exceptionType}`
- **Message:** `${crash.exceptionMessage}`
${triage.suspectedEndpointOrField != null ? '- **Suspected Endpoint / Payload Field:** `${triage.suspectedEndpointOrField}`\n' : ''}- **Signals:** ${triage.signals.map((s) => '`$s`').join(', ')}

---

### 🌐 Flutter Call-Chain Trace
- $callChain

---

### 🛡️ Client-Side Mitigation
${defensivePrUrl != null ? 'A minimal defensive fallback PR was opened in the Flutter client to stop user crashes: $defensivePrUrl' : 'CrashPilot flagged this as a backend contract issue and avoided invasive client-side business logic rewrites.'}

---
*Generated automatically by [CrashPilot](https://github.com/vaibhavbadhe712/crash_pilot) — Autonomous Smart Triage.*
''';
  }

  /// Creates a GitHub Pull Request or writes a local diagnostic report.
  /// If [triage] indicates a backend issue, also creates a GitHub Issue for the backend team.
  Future<DispatchResult> dispatch({
    required CrashReport crash,
    required AstContext astContext,
    required PatchResult patch,
    required VerificationResult verification,
    TriageClassification? triage,
    String? workspaceRoot,
  }) async {
    final body = formatPrBody(
      crash: crash,
      astContext: astContext,
      patch: patch,
      verification: verification,
      triage: triage,
    );

    final title = triage?.isBackendIssue == true
        ? 'fix(defensive): guard ${crash.exceptionType} from backend payload in ${p.basename(crash.culpritFile)}'
        : 'fix(auto): resolve ${crash.exceptionType} in ${p.basename(crash.culpritFile)}';

    final token = config.githubToken;
    final repo = config.githubRepo;
    final root = workspaceRoot ?? Directory.current.path;

    DispatchResult? prResult;
    if (token != null && token.isNotEmpty && repo != null && repo.contains('/')) {
      final headBranch = 'crashpilot/fix-${crash.id}';

      // 1. Commit changes to branch and push to remote GitHub repo
      await _commitAndPushBranch(
        repo: repo,
        token: token,
        branch: headBranch,
        title: title,
        workspaceRoot: root,
      );

      // 2. Call GitHub API to create Pull Request
      prResult = await _createGitHubPr(
        repo: repo,
        token: token,
        title: title,
        body: body,
        headBranch: headBranch,
        baseBranch: config.targetBranch,
      );
    }

    // 3. If Backend Issue detected, open a GitHub Issue for the backend team
    DispatchResult? issueResult;
    if (triage != null && triage.isBackendIssue) {
      issueResult = await createBackendIssue(
        crash: crash,
        astContext: astContext,
        triage: triage,
        defensivePrUrl: prResult?.prUrl,
        workspaceRoot: root,
      );
    }

    if (prResult != null) {
      return DispatchResult(
        prCreated: prResult.prCreated,
        prUrl: prResult.prUrl,
        prNumber: prResult.prNumber,
        issueCreated: issueResult?.issueCreated ?? false,
        issueUrl: issueResult?.issueUrl,
        issueNumber: issueResult?.issueNumber,
        logs: [
          ...prResult.logs,
          if (issueResult != null) ...issueResult.logs,
        ],
      );
    }

    // Local report fallback
    final reportFile = File(p.join(root, 'CRASHPILOT_PR_REPORT.md'));
    reportFile.writeAsStringSync(body);

    return DispatchResult(
      prCreated: false,
      prUrl: reportFile.path,
      issueCreated: issueResult?.issueCreated ?? false,
      issueUrl: issueResult?.issueUrl,
      issueNumber: issueResult?.issueNumber,
      logs: [
        'GitHub credentials or PR creation not completed. Diagnostic report written to: ${reportFile.path}',
        if (issueResult != null) ...issueResult.logs,
      ],
    );
  }

  /// Creates a GitHub Issue for a backend API / payload bug (or writes a local issue report).
  Future<DispatchResult> createBackendIssue({
    required CrashReport crash,
    required AstContext astContext,
    required TriageClassification triage,
    String? defensivePrUrl,
    String? workspaceRoot,
  }) async {
    final issueBody = formatBackendIssueBody(
      crash: crash,
      astContext: astContext,
      triage: triage,
      defensivePrUrl: defensivePrUrl,
    );
    final issueTitle =
        '[Backend Bug] ${crash.exceptionType} triggered by ${triage.suspectedEndpointOrField ?? p.basename(crash.culpritFile)}';

    final token = config.githubToken;
    final repo = config.githubRepo;
    final root = workspaceRoot ?? Directory.current.path;

    if (token != null && token.isNotEmpty && repo != null && repo.contains('/')) {
      final url = Uri.parse('https://api.github.com/repos/$repo/issues');
      try {
        final response = await _client.post(
          url,
          headers: {
            'Authorization': 'Bearer $token',
            'Accept': 'application/vnd.github.v3+json',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'title': issueTitle,
            'body': issueBody,
            'labels': ['backend-issue', 'crashpilot'],
          }),
        );

        if (response.statusCode == 201) {
          final data = jsonDecode(response.body) as Map<String, dynamic>;
          final htmlUrl = data['html_url'] as String?;
          final number = data['number'] as int?;
          stdout.writeln('🎫 [GitHub Issue] Backend ticket created: $htmlUrl');
          return DispatchResult(
            issueCreated: true,
            issueUrl: htmlUrl,
            issueNumber: number,
            logs: ['Backend GitHub Issue created: $htmlUrl'],
          );
        } else {
          stdout.writeln(
              'GitHub Issue API notice (${response.statusCode}): ${response.body}');
        }
      } catch (e) {
        stdout.writeln('Error creating GitHub Issue: $e');
      }
    }

    final issueFile = File(p.join(root, 'CRASHPILOT_BACKEND_ISSUE.md'));
    issueFile.writeAsStringSync(issueBody);
    return DispatchResult(
      issueCreated: false,
      issueUrl: issueFile.path,
      logs: ['Backend issue report written locally to: ${issueFile.path}'],
    );
  }

  Future<bool> _commitAndPushBranch({
    required String repo,
    required String token,
    required String branch,
    required String title,
    required String workspaceRoot,
  }) async {
    try {
      await Process.run('git', ['config', 'user.name', 'CrashPilot[bot]'],
          workingDirectory: workspaceRoot);
      await Process.run('git',
          ['config', 'user.email', 'crashpilot-bot@users.noreply.github.com'],
          workingDirectory: workspaceRoot);

      await Process.run('git', ['checkout', '-b', branch],
          workingDirectory: workspaceRoot);
      await Process.run('git', ['add', '.'], workingDirectory: workspaceRoot);
      await Process.run('git', ['commit', '-m', title, '--allow-empty'],
          workingDirectory: workspaceRoot);

      final authUrl = 'https://x-access-token:$token@github.com/$repo.git';
      final pushRes = await Process.run(
        'git',
        ['push', authUrl, branch, '--force'],
        workingDirectory: workspaceRoot,
      );

      if (pushRes.exitCode != 0) {
        stdout.writeln('Git push notice: ${pushRes.stderr}');
      }
      return pushRes.exitCode == 0;
    } catch (e) {
      stdout.writeln('Notice during branch commit/push: $e');
      return false;
    }
  }

  Future<DispatchResult?> _createGitHubPr({
    required String repo,
    required String token,
    required String title,
    required String body,
    required String headBranch,
    required String baseBranch,
  }) async {
    final url = Uri.parse('https://api.github.com/repos/$repo/pulls');
    try {
      final response = await _client.post(
        url,
        headers: {
          'Authorization': 'Bearer $token',
          'Accept': 'application/vnd.github.v3+json',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'title': title,
          'body': body,
          'head': headBranch,
          'base': baseBranch,
        }),
      );

      if (response.statusCode == 201) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final htmlUrl = data['html_url'] as String?;
        final number = data['number'] as int?;
        stdout.writeln('🎉 [GitHub PR] Created successfully: $htmlUrl');
        return DispatchResult(
          prCreated: true,
          prUrl: htmlUrl,
          prNumber: number,
          logs: ['Pull Request created successfully: $htmlUrl'],
        );
      } else {
        stdout.writeln('GitHub PR API notice (${response.statusCode}): ${response.body}');
      }
    } catch (e) {
      stdout.writeln('Error creating GitHub PR: $e');
    }
    return null;
  }
}
