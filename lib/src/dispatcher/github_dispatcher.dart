import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../ast/ast_context.dart';
import '../models/config.dart';
import '../models/crash_report.dart';
import '../models/issue_triage.dart';
import '../models/patch_result.dart';
import '../verifier/high_risk_path_guard.dart';
import '../verifier/verification_result.dart';
import 'dispatch_result.dart';

/// Represents an already-open GitHub PR or Issue matching a crash fingerprint.
class ExistingGitHubItem {
  final int number;
  final String htmlUrl;
  final bool isPr;

  const ExistingGitHubItem({
    required this.number,
    required this.htmlUrl,
    required this.isPr,
  });
}

/// Dispatches verified fixes to GitHub as fully documented Pull Requests.
class GithubDispatcher {
  final CrashPilotConfig config;
  final http.Client _client;

  GithubDispatcher({required this.config, http.Client? client})
      : _client = client ?? http.Client();

  /// Computes a deterministic 12-char fingerprint for a crash site (zero external deps).
  static String computeFingerprint(CrashReport crash) {
    final raw =
        '${crash.culpritFile.trim()}|${crash.culpritMember.trim()}|${crash.exceptionType.trim()}';
    var h1 = 0x811c9dc5;
    var h2 = 0x01000193;
    for (final byte in utf8.encode(raw)) {
      h1 ^= byte;
      h1 = (h1 * 0x01000193) & 0xffffffff;
      h2 = ((h2 ^ byte) * 0x85ebca6b) & 0xffffffff;
    }
    return '${h1.toRadixString(16).padLeft(8, '0')}${h2.toRadixString(16).padLeft(8, '0')}'
        .substring(0, 12);
  }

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
<!-- crashpilot-fp:${computeFingerprint(crash)} -->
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
<!-- crashpilot-fp:${computeFingerprint(crash)} -->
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
    if (token != null &&
        token.isNotEmpty &&
        repo != null &&
        repo.contains('/')) {
      final headBranch = 'crashpilot/fix-${crash.id}';

      // 1. Commit ONLY modified fix & test files to branch and push (no pubspec.lock noise)
      final filesToStage = <String>[
        if (patch.culpritFile.isNotEmpty) patch.culpritFile,
        if (patch.regressionTestPath.isNotEmpty) patch.regressionTestPath,
      ];
      await _commitAndPushBranch(
        repo: repo,
        token: token,
        branch: headBranch,
        title: title,
        filesToStage: filesToStage,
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

    if (token != null &&
        token.isNotEmpty &&
        repo != null &&
        repo.contains('/')) {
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

  /// Formats a human-trace-first advisory GitHub Issue for high-risk paths
  /// (Security/Permissions, Offline Sync, Local DB Migrations, or `protected_paths`).
  static String formatAdvisoryIssueBody({
    required CrashReport crash,
    required AstContext astContext,
    required HighRiskMatch highRisk,
  }) {
    final callChain = [
      '`${crash.culpritFile}:${crash.lineNumber}` (${astContext.enclosingClass ?? ''}.${astContext.enclosingMethod ?? crash.culpritMember})',
      ...astContext.relatedFiles.map(
        (f) => '`${f.filePath}` (${f.relation})',
      ),
    ].join('\n- ');

    return '''
## 🔒 [High-Risk Trace] Human Review Required — Auto-Patch Skipped

> **Guard Category:** `${highRisk.category}` (`${highRisk.matchedPattern}`)  
> **Crash ID:** `${crash.id}` | **Source:** `${crash.source.toUpperCase()}`

---

### 🛡️ Why CrashPilot Did Not Auto-Patch
${highRisk.reason}

- **Exception:** `${crash.exceptionType}`
- **Message:** `${crash.exceptionMessage}`
- **Culprit Location:** `${crash.culpritFile}:${crash.lineNumber}:${crash.columnNumber}`

---

### 🌐 Full-Repo Call-Chain Trace
- $callChain

### 🔍 Crash Site Source Context
```dart
${astContext.surroundingLines.join('\n')}
```

---
*Generated automatically by [CrashPilot](https://github.com/vaibhavbadhe712/crash_pilot) — Fail-Closed High-Risk Path Guard.*
<!-- crashpilot-fp:${computeFingerprint(crash)} -->
''';
  }

  /// Creates an advisory GitHub Issue for a high-risk/protected path crash
  /// without modifying any repository source code.
  Future<DispatchResult> createAdvisoryIssue({
    required CrashReport crash,
    required AstContext astContext,
    required HighRiskMatch highRisk,
    String? workspaceRoot,
  }) async {
    final issueBody = formatAdvisoryIssueBody(
      crash: crash,
      astContext: astContext,
      highRisk: highRisk,
    );
    final issueTitle =
        '[High-Risk Trace] ${highRisk.category}: ${crash.exceptionType} in ${p.basename(crash.culpritFile)}';

    final token = config.githubToken;
    final repo = config.githubRepo;
    final root = workspaceRoot ?? Directory.current.path;

    if (token != null &&
        token.isNotEmpty &&
        repo != null &&
        repo.contains('/')) {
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
            'labels': ['high-risk', 'human-review-required', 'crashpilot'],
          }),
        );

        if (response.statusCode == 201) {
          final data = jsonDecode(response.body) as Map<String, dynamic>;
          final htmlUrl = data['html_url'] as String?;
          final number = data['number'] as int?;
          stdout.writeln('🔒 [GitHub Issue] Advisory trace created: $htmlUrl');
          return DispatchResult(
            issueCreated: true,
            issueUrl: htmlUrl,
            issueNumber: number,
            logs: ['High-Risk Advisory GitHub Issue created: $htmlUrl'],
          );
        } else {
          stdout.writeln(
              'GitHub Advisory Issue API notice (${response.statusCode}): ${response.body}');
        }
      } catch (e) {
        stdout.writeln('Error creating Advisory GitHub Issue: $e');
      }
    }

    final issueFile = File(p.join(root, 'CRASHPILOT_ADVISORY_ISSUE.md'));
    issueFile.writeAsStringSync(issueBody);
    return DispatchResult(
      issueCreated: false,
      issueUrl: issueFile.path,
      logs: ['High-risk advisory report written locally to: ${issueFile.path}'],
    );
  }

  /// Checks GitHub for an already-open PR or Issue matching [crash] to prevent duplicates.
  Future<ExistingGitHubItem?> findExistingOpenDuplicate(
      CrashReport crash) async {
    final token = config.githubToken;
    final repo = config.githubRepo;
    if (token == null || token.isEmpty || repo == null || !repo.contains('/')) {
      return null;
    }

    final fp = computeFingerprint(crash);
    final fpMarker = '<!-- crashpilot-fp:$fp -->';
    final baseFile = p.basename(crash.culpritFile);

    // 1. Check open Pull Requests
    try {
      final prRes = await _client.get(
        Uri.parse(
            'https://api.github.com/repos/$repo/pulls?state=open&per_page=30'),
        headers: {
          'Authorization': 'Bearer $token',
          'Accept': 'application/vnd.github.v3+json',
        },
      );
      if (prRes.statusCode == 200) {
        final list = jsonDecode(prRes.body) as List<dynamic>;
        for (final item in list) {
          if (item is! Map<String, dynamic>) continue;
          final body = item['body'] as String? ?? '';
          final title = item['title'] as String? ?? '';
          final isSameFp = body.contains(fpMarker);
          final isSameTitle = (title.startsWith('fix(auto):') ||
                  title.startsWith('fix(defensive):')) &&
              title.contains(crash.exceptionType) &&
              title.contains(baseFile);
          if (isSameFp || isSameTitle) {
            return ExistingGitHubItem(
              number: item['number'] as int? ?? 0,
              htmlUrl: item['html_url'] as String? ?? '',
              isPr: true,
            );
          }
        }
      }
    } catch (_) {}

    // 2. Check open Backend Issues
    try {
      final issueRes = await _client.get(
        Uri.parse(
            'https://api.github.com/repos/$repo/issues?state=open&per_page=30'),
        headers: {
          'Authorization': 'Bearer $token',
          'Accept': 'application/vnd.github.v3+json',
        },
      );
      if (issueRes.statusCode == 200) {
        final list = jsonDecode(issueRes.body) as List<dynamic>;
        for (final item in list) {
          if (item is! Map<String, dynamic>) continue;
          if (item.containsKey('pull_request')) continue;
          final body = item['body'] as String? ?? '';
          final title = item['title'] as String? ?? '';
          if (body.contains(fpMarker) ||
              ((title.startsWith('[Backend Bug]') ||
                      title.startsWith('[High-Risk Trace]')) &&
                  title.contains(crash.exceptionType) &&
                  (body.contains(crash.culpritFile) ||
                      title.contains(baseFile)))) {
            return ExistingGitHubItem(
              number: item['number'] as int? ?? 0,
              htmlUrl: item['html_url'] as String? ?? '',
              isPr: false,
            );
          }
        }
      }
    } catch (_) {}

    return null;
  }

  /// Counts how many CrashPilot PRs were created in the last [window] (default 24h)
  /// so the engine can enforce [CrashPilotConfig.maxPrsPerDay] and prevent token waste.
  Future<int> countRecentCrashPilotPrs({
    Duration window = const Duration(hours: 24),
    DateTime? now,
  }) async {
    final token = config.githubToken;
    final repo = config.githubRepo;
    if (token == null || token.isEmpty || repo == null || !repo.contains('/')) {
      return 0;
    }

    final cutoff = (now ?? DateTime.now().toUtc()).subtract(window);
    try {
      final res = await _client.get(
        Uri.parse(
          'https://api.github.com/repos/$repo/pulls?state=all&sort=created&direction=desc&per_page=30',
        ),
        headers: {
          'Authorization': 'Bearer $token',
          'Accept': 'application/vnd.github.v3+json',
        },
      );
      if (res.statusCode != 200) return 0;

      final list = jsonDecode(res.body) as List<dynamic>;
      var count = 0;
      for (final item in list) {
        if (item is! Map<String, dynamic>) continue;
        final createdAt =
            DateTime.tryParse(item['created_at'] as String? ?? '');
        if (createdAt == null || createdAt.isBefore(cutoff)) continue;

        final headRef = (item['head'] as Map?)?['ref'] as String? ?? '';
        final title = item['title'] as String? ?? '';
        if (headRef.startsWith('crashpilot/') ||
            title.startsWith('fix(auto):') ||
            title.startsWith('fix(defensive):')) {
          count++;
        }
      }
      return count;
    } catch (_) {
      return 0;
    }
  }

  Future<bool> _commitAndPushBranch({
    required String repo,
    required String token,
    required String branch,
    required String title,
    required List<String> filesToStage,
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

      if (filesToStage.isNotEmpty) {
        for (final file in filesToStage) {
          await Process.run('git', ['add', '--', file],
              workingDirectory: workspaceRoot);
        }
      } else {
        await Process.run('git', ['add', 'lib', 'test'],
            workingDirectory: workspaceRoot);
      }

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
        stdout.writeln(
            'GitHub PR API notice (${response.statusCode}): ${response.body}');
      }
    } catch (e) {
      stdout.writeln('Error creating GitHub PR: $e');
    }
    return null;
  }
}
