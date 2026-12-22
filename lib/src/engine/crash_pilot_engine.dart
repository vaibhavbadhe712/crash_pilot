import '../ai/ai_provider.dart';
import '../ai/ai_provider_factory.dart';
import '../ast/ast_context.dart';
import '../ast/dart_ast_analyzer.dart';
import '../ast/repo_context_engine.dart';
import '../dispatcher/dispatch_result.dart';
import '../dispatcher/github_dispatcher.dart';
import '../dispatcher/notification_dispatcher.dart';
import '../dispatcher/shorebird_dispatcher.dart';
import '../models/config.dart';
import '../models/crash_report.dart';
import '../models/issue_triage.dart';
import '../models/patch_result.dart';
import '../triage/issue_classifier.dart';
import '../verifier/high_risk_path_guard.dart';
import '../verifier/patch_applier.dart';
import '../verifier/reflection_loop.dart';
import '../verifier/sandbox_verifier.dart';
import '../verifier/verification_result.dart';

/// Comprehensive result of a CrashPilot self-healing run.
class CrashPilotResult {
  final bool success;
  final CrashReport crash;
  final AstContext astContext;
  final TriageClassification? triage;
  final PatchResult? patch;
  final VerificationResult? verification;
  final DispatchResult? githubDispatch;
  final DispatchResult? shorebirdDispatch;
  final String? skippedReason;
  final String summary;
  final List<String> logs;

  const CrashPilotResult({
    required this.success,
    required this.crash,
    required this.astContext,
    this.triage,
    this.patch,
    this.verification,
    this.githubDispatch,
    this.shorebirdDispatch,
    this.skippedReason,
    required this.summary,
    this.logs = const [],
  });

  Map<String, dynamic> toMap() => {
        'success': success,
        'crash': crash.toMap(),
        'astContext': astContext.toMap(),
        'triage': triage?.toMap(),
        'patch': patch?.toMap(),
        'verification': verification?.toMap(),
        'githubDispatch': githubDispatch?.toMap(),
        'shorebirdDispatch': shorebirdDispatch?.toMap(),
        'skippedReason': skippedReason,
        'summary': summary,
        'logs': logs,
      };
}

/// The Master Autonomous Orchestrator of CrashPilot.
class CrashPilotEngine {
  final CrashPilotConfig config;
  final String workspaceRoot;
  final AiProvider _aiProvider;
  final SandboxVerifier _verifier;
  final PatchApplier _applier;
  final GithubDispatcher _githubDispatcher;
  final NotificationDispatcher _notificationDispatcher;
  final ShorebirdDispatcher _shorebirdDispatcher;
  final void Function(String message)? onLog;

  CrashPilotEngine({
    CrashPilotConfig? config,
    String? workspaceRoot,
    AiProvider? customAiProvider,
    SandboxVerifier? customVerifier,
    GithubDispatcher? customGithubDispatcher,
    NotificationDispatcher? customNotificationDispatcher,
    this.onLog,
  })  : config = config ?? CrashPilotConfig.load(),
        workspaceRoot = workspaceRoot ?? '',
        _aiProvider = customAiProvider ??
            AiProviderFactory.create(config ?? CrashPilotConfig.load()),
        _verifier =
            customVerifier ?? SandboxVerifier(workspaceRoot: workspaceRoot),
        _applier = PatchApplier(workspaceRoot: workspaceRoot),
        _githubDispatcher = customGithubDispatcher ??
            GithubDispatcher(config: config ?? CrashPilotConfig.load()),
        _notificationDispatcher = customNotificationDispatcher ??
            NotificationDispatcher(config: config ?? CrashPilotConfig.load()),
        _shorebirdDispatcher =
            ShorebirdDispatcher(config: config ?? CrashPilotConfig.load());

  /// Ingests a [CrashReport], analyzes the code AST, synthesizes and verifies a patch,
  /// and dispatches the result to GitHub and Shorebird.
  Future<CrashPilotResult> heal(CrashReport crash) async {
    final logs = <String>[];
    void log(String msg) {
      logs.add(msg);
      if (onLog != null) onLog!(msg);
    }

    log('🚨 [Crash Ingestion] Processing: ${crash.exceptionType} at ${crash.culpritFile}:${crash.lineNumber}');

    // Step 1: AST Code Intelligence + Full-Repo Call-Chain Context
    log('🔍 [AST Intelligence] Extracting Abstract Syntax Tree context...');
    final rootPath = workspaceRoot.isNotEmpty ? workspaceRoot : null;
    final primaryAst = DartAstAnalyzer.analyzeFile(
      filePath: crash.culpritFile,
      line: crash.lineNumber,
      column: crash.columnNumber,
      workspaceRoot: rootPath,
    );

    final astContext = RepoContextEngine.buildContext(
      crash: crash,
      primaryAst: primaryAst,
      workspaceRoot: rootPath,
    );

    log('📌 [AST Match] Enclosing Class: ${astContext.enclosingClass ?? "None"}, Method: ${astContext.enclosingMethod ?? "None"}');
    if (astContext.relatedFiles.isNotEmpty) {
      log('🌐 [Repo Context] Mapped ${astContext.relatedFiles.length} related call-chain/dependency files: ${astContext.relatedFiles.map((f) => f.filePath).join(', ')}');
    }

    // Step 1b: Backend vs Frontend Smart Triage
    final heuristicTriage = IssueClassifier.classify(
      crash: crash,
      astContext: astContext,
    );
    log('🧠 [Smart Triage] Preliminary origin: ${heuristicTriage.origin.name.toUpperCase()} (${(heuristicTriage.confidence * 100).round()}%)');

    // Step 1c: Pre-AI De-duplication Guard (saves AI tokens on repeated crashes)
    final existing = await _githubDispatcher.findExistingOpenDuplicate(crash);
    if (existing != null) {
      final kind = existing.isPr ? 'PR' : 'Issue';
      log('⏭️ [De-duplication] Open $kind #${existing.number} already exists (${existing.htmlUrl}). Skipping AI synthesis to save tokens.');
      return CrashPilotResult(
        success: true,
        crash: crash,
        astContext: astContext,
        triage: heuristicTriage,
        skippedReason: 'duplicate',
        summary:
            'Skipped duplicate crash: Open $kind #${existing.number} already exists.',
        logs: logs,
      );
    }

    // Step 1c-2: High-Risk / Protected Path Guard (Fail-Closed Advisory Issue-Only Mode)
    final highRiskMatch = HighRiskPathGuard.inspect(
      crash: crash,
      astContext: astContext,
      protectedPaths: config.protectedPaths,
      enableDefaultGuard: config.enableHighRiskGuard,
    );
    if (highRiskMatch != null) {
      log('🔒 [High-Risk Guard] ${highRiskMatch.category} detected (${highRiskMatch.matchedPattern}). Skipping auto-patch; opening advisory GitHub Issue for human trace.');
      final advisoryDispatch = await _githubDispatcher.createAdvisoryIssue(
        crash: crash,
        astContext: astContext,
        highRisk: highRiskMatch,
        workspaceRoot: rootPath,
      );
      if (_notificationDispatcher.hasAnyWebhook) {
        final notifyLogs = await _notificationDispatcher.notifyAll(
          crash: crash,
          triage: heuristicTriage,
          dispatchResult: advisoryDispatch,
          customStatusMessage:
              'High-risk ${highRiskMatch.category} path: auto-patch skipped, human review required.',
        );
        for (final nl in notifyLogs) {
          log(nl);
        }
      }
      return CrashPilotResult(
        success: true,
        crash: crash,
        astContext: astContext,
        triage: heuristicTriage,
        githubDispatch: advisoryDispatch,
        skippedReason: 'high_risk_protected_path',
        summary:
            'High-risk ${highRiskMatch.category} crash routed to advisory GitHub Issue without modifying code.',
        logs: logs,
      );
    }

    // Step 1d: Daily Rate-Limit Guard (max PRs per 24h to control releases & AI token spend)
    if (config.maxPrsPerDay > 0) {
      final recentPrCount = await _githubDispatcher.countRecentCrashPilotPrs();
      if (recentPrCount >= config.maxPrsPerDay) {
        log('🛑 [Rate Limit] Daily limit ($recentPrCount/${config.maxPrsPerDay} PRs in 24h) reached. Skipping AI synthesis to save tokens.');
        final notifyLogs = await _notificationDispatcher.notifyAll(
          crash: crash,
          triage: heuristicTriage,
          customStatusMessage:
              'Daily rate limit ($recentPrCount/${config.maxPrsPerDay} PRs/24h) reached; crash queued without AI spend.',
        );
        for (final nl in notifyLogs) {
          log(nl);
        }
        return CrashPilotResult(
          success: true,
          crash: crash,
          astContext: astContext,
          triage: heuristicTriage,
          skippedReason: 'rate_limit',
          summary:
              'Skipped due to daily rate limit ($recentPrCount/${config.maxPrsPerDay} PRs/24h).',
          logs: logs,
        );
      }
    }

    // Step 1e: Backend-Only Policy Guard (if pr_on_backend_issue == false, skip client PR & AI spend)
    if (!config.prOnBackendIssue && heuristicTriage.isBackendIssue) {
      log('🎫 [Backend Policy] pr_on_backend_issue is false. Skipping client PR & AI synthesis; opening Backend Issue directly.');
      final issueDispatch = await _githubDispatcher.createBackendIssue(
        crash: crash,
        astContext: astContext,
        triage: heuristicTriage,
        workspaceRoot: rootPath,
      );
      final notifyLogs = await _notificationDispatcher.notifyAll(
        crash: crash,
        triage: heuristicTriage,
        dispatchResult: issueDispatch,
      );
      for (final nl in notifyLogs) {
        log(nl);
      }
      return CrashPilotResult(
        success: true,
        crash: crash,
        astContext: astContext,
        triage: heuristicTriage,
        githubDispatch: issueDispatch,
        skippedReason: 'backend_issue_only',
        summary:
            'Backend issue flagged and ticketed without modifying client code.',
        logs: logs,
      );
    }

    // Step 2: Verification Reflection Loop
    final loop = ReflectionLoop(
      aiProvider: _aiProvider,
      verifier: _verifier,
      applier: _applier,
      maxRetries: config.maxRetries,
      onLog: log,
    );

    final loopResult = await loop.run(crash: crash, astContext: astContext);

    final finalTriage = IssueClassifier.mergeWithAi(
      heuristic: heuristicTriage,
      aiOrigin: IssueOrigin.fromString(loopResult.finalPatch.issueOrigin),
      aiBackendDetails: loopResult.finalPatch.backendIssueDetails,
    );

    if (finalTriage.isBackendIssue) {
      log('🚨 [Backend Issue Confirmed] ${finalTriage.reason}');
    }

    if (!loopResult.success) {
      log('❌ Self-healing could not produce a verified patch within retry limits.');
      DispatchResult? backendIssueDispatch;
      if (finalTriage.isBackendIssue) {
        log('🎫 [GitHub Issue] Creating backend bug ticket despite client patch failure...');
        backendIssueDispatch = await _githubDispatcher.createBackendIssue(
          crash: crash,
          astContext: astContext,
          triage: finalTriage,
          workspaceRoot: rootPath,
        );
      }
      return CrashPilotResult(
        success: false,
        crash: crash,
        astContext: astContext,
        triage: finalTriage,
        patch: loopResult.finalPatch,
        verification: loopResult.verificationResult,
        githubDispatch: backendIssueDispatch,
        summary: 'Verification failed: Patch rolled back safely.',
        logs: logs,
      );
    }

    // Step 3: Dispatch to GitHub (PR + Backend Issue if applicable)
    log('📬 [GitHub Dispatch] Creating diagnostic Pull Request...');
    final ghResult = await _githubDispatcher.dispatch(
      crash: crash,
      astContext: astContext,
      patch: loopResult.finalPatch,
      verification: loopResult.verificationResult,
      triage: finalTriage,
      workspaceRoot: rootPath,
    );

    // Step 4: Team Notifications (Slack / Discord / Microsoft Teams)
    if (_notificationDispatcher.hasAnyWebhook) {
      final notifyLogs = await _notificationDispatcher.notifyAll(
        crash: crash,
        triage: finalTriage,
        dispatchResult: ghResult,
      );
      for (final nl in notifyLogs) {
        log(nl);
      }
    }

    // Step 5: Dispatch to Shorebird (if enabled)
    DispatchResult? shorebirdResult;
    if (config.autoShorebirdPatch) {
      log('⚡ [Shorebird Dispatch] Initiating OTA hot-patch deployment...');
      shorebirdResult = await _shorebirdDispatcher.dispatchPatch(
        patch: loopResult.finalPatch,
        workspaceRoot: workspaceRoot.isNotEmpty ? workspaceRoot : '.',
      );
    }

    log('🎉 [Success] Crash successfully healed, verified, and dispatched!');

    return CrashPilotResult(
      success: true,
      crash: crash,
      astContext: astContext,
      triage: finalTriage,
      patch: loopResult.finalPatch,
      verification: loopResult.verificationResult,
      githubDispatch: ghResult,
      shorebirdDispatch: shorebirdResult,
      summary:
          'Crash ${crash.id} autonomously healed and verified in ${loopResult.totalTurns} turns.',
      logs: logs,
    );
  }
}
