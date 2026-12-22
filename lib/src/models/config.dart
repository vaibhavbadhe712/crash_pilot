import 'dart:io';
import 'package:meta/meta.dart';
import 'package:yaml/yaml.dart';

/// Configuration options for the CrashPilot engine.
@immutable
class CrashPilotConfig {
  final String aiProvider; // 'gemini', 'claude', 'openai', 'ollama'
  final String? geminiApiKey;
  final String? anthropicApiKey;
  final String? openaiApiKey;
  final String geminiModel;
  final String claudeModel;
  final String openaiModel;
  final bool autoShorebirdPatch;
  final bool dryRun;
  final int maxRetries;
  final int maxPrsPerDay;
  final bool prOnBackendIssue;
  final String targetBranch;
  final String? githubToken;
  final String? githubRepo; // 'owner/repo'
  final String? shorebirdToken;
  final String? slackWebhookUrl;
  final String? discordWebhookUrl;
  final String? teamsWebhookUrl;
  final String? symbolsPath;
  final List<String> protectedPaths;
  final bool enableHighRiskGuard;

  const CrashPilotConfig({
    this.aiProvider = 'gemini',
    this.geminiApiKey,
    this.anthropicApiKey,
    this.openaiApiKey,
    this.geminiModel = 'gemini-1.5-flash',
    this.claudeModel = 'claude-3-5-sonnet-20241022',
    this.openaiModel = 'gpt-4o',
    this.autoShorebirdPatch = false,
    this.dryRun = false,
    this.maxRetries = 2,
    this.maxPrsPerDay = 3,
    this.prOnBackendIssue = true,
    this.targetBranch = 'main',
    this.githubToken,
    this.githubRepo,
    this.shorebirdToken,
    this.slackWebhookUrl,
    this.discordWebhookUrl,
    this.teamsWebhookUrl,
    this.symbolsPath,
    this.protectedPaths = const [],
    this.enableHighRiskGuard = true,
  });

  /// Loads configuration from `crashpilot.yaml` if it exists, overlaid with environment variables.
  factory CrashPilotConfig.load({String? configPath}) {
    final file = File(configPath ?? 'crashpilot.yaml');
    Map<dynamic, dynamic> yamlMap = const {};
    if (file.existsSync()) {
      try {
        final parsed = loadYaml(file.readAsStringSync());
        if (parsed is Map && parsed['crashpilot'] is Map) {
          yamlMap = parsed['crashpilot'] as Map;
        } else if (parsed is Map) {
          yamlMap = parsed;
        }
      } catch (_) {}
    }

    final env = Platform.environment;

    final provider = (yamlMap['ai_provider'] as String?) ??
        env['CRASHPILOT_AI_PROVIDER'] ??
        'gemini';

    return CrashPilotConfig(
      aiProvider: provider.toLowerCase(),
      geminiApiKey: (yamlMap['gemini_api_key'] as String?) ??
          env['GEMINI_API_KEY'] ??
          env['GOOGLE_API_KEY'],
      anthropicApiKey:
          (yamlMap['anthropic_api_key'] as String?) ?? env['ANTHROPIC_API_KEY'],
      openaiApiKey:
          (yamlMap['openai_api_key'] as String?) ?? env['OPENAI_API_KEY'],
      geminiModel: (yamlMap['gemini_model'] as String?) ??
          env['GEMINI_MODEL'] ??
          'gemini-1.5-pro',
      claudeModel: (yamlMap['claude_model'] as String?) ??
          env['CLAUDE_MODEL'] ??
          'claude-3-5-sonnet-20241022',
      openaiModel: (yamlMap['openai_model'] as String?) ??
          env['OPENAI_MODEL'] ??
          'gpt-4o',
      autoShorebirdPatch: (yamlMap['auto_shorebird_patch'] as bool?) ??
          (env['AUTO_SHOREBIRD_PATCH'] == 'true'),
      dryRun: (yamlMap['dry_run'] as bool?) ?? (env['DRY_RUN'] == 'true'),
      maxRetries: (yamlMap['max_retries'] as int?) ?? 2,
      maxPrsPerDay: (yamlMap['max_prs_per_day'] as int?) ??
          int.tryParse(env['MAX_PRS_PER_DAY'] ?? '') ??
          3,
      prOnBackendIssue: (yamlMap['pr_on_backend_issue'] as bool?) ??
          (env['PR_ON_BACKEND_ISSUE'] != 'false'),
      targetBranch: (yamlMap['target_branch'] as String?) ??
          env['TARGET_BRANCH'] ??
          'main',
      githubToken: (yamlMap['github_token'] as String?) ??
          env['GITHUB_TOKEN'] ??
          env['GH_TOKEN'],
      githubRepo:
          (yamlMap['github_repo'] as String?) ?? env['GITHUB_REPOSITORY'],
      shorebirdToken:
          (yamlMap['shorebird_token'] as String?) ?? env['SHOREBIRD_TOKEN'],
      slackWebhookUrl:
          (yamlMap['slack_webhook_url'] as String?) ?? env['SLACK_WEBHOOK_URL'],
      discordWebhookUrl: (yamlMap['discord_webhook_url'] as String?) ??
          env['DISCORD_WEBHOOK_URL'],
      teamsWebhookUrl:
          (yamlMap['teams_webhook_url'] as String?) ?? env['TEAMS_WEBHOOK_URL'],
      symbolsPath: (yamlMap['symbols_path'] as String?) ?? env['SYMBOLS_PATH'],
      protectedPaths: _parseStringList(
        yamlMap['protected_paths'],
        env['PROTECTED_PATHS'],
      ),
      enableHighRiskGuard: (yamlMap['high_risk_guard'] as bool?) ??
          (env['HIGH_RISK_GUARD'] != 'false'),
    );
  }

  static List<String> _parseStringList(dynamic yamlValue, String? envValue) {
    if (yamlValue is YamlList) {
      return yamlValue
          .map((e) => e.toString().trim())
          .where((s) => s.isNotEmpty)
          .toList();
    }
    if (yamlValue is List) {
      return yamlValue
          .map((e) => e.toString().trim())
          .where((s) => s.isNotEmpty)
          .toList();
    }
    if (envValue != null && envValue.trim().isNotEmpty) {
      return envValue
          .split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
    }
    return const [];
  }

  /// Generates sample default YAML configuration content.
  static String sampleYaml() => '''
# CrashPilot Configuration
# Autonomous Self-Healing & Shorebird Hot-Patch Bot for Flutter Apps
crashpilot:
  # AI Provider: 'gemini', 'claude', or 'openai'
  ai_provider: gemini
  
  # Models to use (optional overrides)
  gemini_model: gemini-2.0-flash
  # claude_model: claude-3-5-sonnet-20241022
  # openai_model: gpt-4o

  # Deployment settings
  # Set to true to automatically dispatch OTA patch via Shorebird CLI
  auto_shorebird_patch: false

  # Cost, Rate-Limit & Smart Triage Controls
  max_retries: 2
  max_prs_per_day: 3
  pr_on_backend_issue: true
  target_branch: main

  # Optional Team Notifications (or set SLACK_WEBHOOK_URL / DISCORD_WEBHOOK_URL / TEAMS_WEBHOOK_URL env)
  # slack_webhook_url: https://hooks.slack.com/services/...
  # discord_webhook_url: https://discord.com/api/webhooks/...
  # teams_webhook_url: https://yourorg.webhook.office.com/webhookb2/...
''';
}
