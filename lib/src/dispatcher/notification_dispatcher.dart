import 'dart:convert';
import 'package:http/http.dart' as http;

import '../models/config.dart';
import '../models/crash_report.dart';
import '../models/issue_triage.dart';
import 'dispatch_result.dart';

/// Dispatches real-time CrashPilot incident alerts to Slack, Discord, and Microsoft Teams.
class NotificationDispatcher {
  final CrashPilotConfig config;
  final http.Client _client;

  NotificationDispatcher({required this.config, http.Client? client})
      : _client = client ?? http.Client();

  bool get hasAnyWebhook =>
      (config.slackWebhookUrl?.isNotEmpty == true) ||
      (config.discordWebhookUrl?.isNotEmpty == true) ||
      (config.teamsWebhookUrl?.isNotEmpty == true);

  /// Sends notifications to all configured team channels. Returns list of status logs.
  Future<List<String>> notifyAll({
    required CrashReport crash,
    TriageClassification? triage,
    DispatchResult? dispatchResult,
    String? customStatusMessage,
  }) async {
    final logs = <String>[];

    if (config.slackWebhookUrl != null && config.slackWebhookUrl!.isNotEmpty) {
      final ok = await _sendSlack(
        webhookUrl: config.slackWebhookUrl!,
        crash: crash,
        triage: triage,
        dispatchResult: dispatchResult,
        customStatusMessage: customStatusMessage,
      );
      logs.add(
          ok ? '📣 Slack notification sent.' : '⚠️ Slack notification failed.');
    }

    if (config.discordWebhookUrl != null &&
        config.discordWebhookUrl!.isNotEmpty) {
      final ok = await _sendDiscord(
        webhookUrl: config.discordWebhookUrl!,
        crash: crash,
        triage: triage,
        dispatchResult: dispatchResult,
        customStatusMessage: customStatusMessage,
      );
      logs.add(ok
          ? '📣 Discord notification sent.'
          : '⚠️ Discord notification failed.');
    }

    if (config.teamsWebhookUrl != null && config.teamsWebhookUrl!.isNotEmpty) {
      final ok = await _sendTeams(
        webhookUrl: config.teamsWebhookUrl!,
        crash: crash,
        triage: triage,
        dispatchResult: dispatchResult,
        customStatusMessage: customStatusMessage,
      );
      logs.add(ok
          ? '📣 Microsoft Teams notification sent.'
          : '⚠️ Microsoft Teams notification failed.');
    }

    return logs;
  }

  Future<bool> _sendSlack({
    required String webhookUrl,
    required CrashReport crash,
    TriageClassification? triage,
    DispatchResult? dispatchResult,
    String? customStatusMessage,
  }) async {
    final isBackend = triage?.isBackendIssue == true;
    final header = isBackend
        ? '🚨 *CrashPilot: Backend API / Payload Issue Detected*'
        : '🚀 *CrashPilot: Autonomous Self-Heal Complete*';

    final lines = <String>[
      header,
      '*Exception:* `${crash.exceptionType}`',
      '*Location:* `${crash.culpritFile}:${crash.lineNumber}`',
      if (triage != null)
        '*Triage Origin:* `${triage.origin.name.toUpperCase()}`',
      if (triage?.suspectedEndpointOrField != null)
        '*Suspected Field/API:* `${triage!.suspectedEndpointOrField}`',
      if (dispatchResult?.prCreated == true && dispatchResult?.prUrl != null)
        '*Pull Request:* ${dispatchResult!.prUrl}',
      if (dispatchResult?.issueCreated == true &&
          dispatchResult?.issueUrl != null)
        '*Backend Ticket:* ${dispatchResult!.issueUrl}',
      if (customStatusMessage != null) '*Status:* $customStatusMessage',
    ];

    return _postJson(webhookUrl, {'text': lines.join('\n')});
  }

  Future<bool> _sendDiscord({
    required String webhookUrl,
    required CrashReport crash,
    TriageClassification? triage,
    DispatchResult? dispatchResult,
    String? customStatusMessage,
  }) async {
    final isBackend = triage?.isBackendIssue == true;
    final fields = <Map<String, dynamic>>[
      {
        'name': 'Exception',
        'value': '`${crash.exceptionType}`',
        'inline': false
      },
      {
        'name': 'Location',
        'value': '`${crash.culpritFile}:${crash.lineNumber}`',
        'inline': true,
      },
      if (triage != null)
        {
          'name': 'Triage Origin',
          'value': triage.origin.name.toUpperCase(),
          'inline': true,
        },
      if (triage?.suspectedEndpointOrField != null)
        {
          'name': 'Suspected Field/API',
          'value': '`${triage!.suspectedEndpointOrField}`',
          'inline': false,
        },
      if (dispatchResult?.prCreated == true && dispatchResult?.prUrl != null)
        {
          'name': 'Pull Request',
          'value': dispatchResult!.prUrl!,
          'inline': false
        },
      if (dispatchResult?.issueCreated == true &&
          dispatchResult?.issueUrl != null)
        {
          'name': 'Backend Issue',
          'value': dispatchResult!.issueUrl!,
          'inline': false
        },
      if (customStatusMessage != null)
        {'name': 'Status', 'value': customStatusMessage, 'inline': false},
    ];

    final payload = {
      'embeds': [
        {
          'title': isBackend
              ? '🚨 CrashPilot: Backend Issue Detected'
              : '🚀 CrashPilot: Self-Heal Verified',
          'color': isBackend ? 0xF59E0B : 0x10B981,
          'fields': fields,
        }
      ],
    };

    return _postJson(webhookUrl, payload);
  }

  Future<bool> _sendTeams({
    required String webhookUrl,
    required CrashReport crash,
    TriageClassification? triage,
    DispatchResult? dispatchResult,
    String? customStatusMessage,
  }) async {
    final isBackend = triage?.isBackendIssue == true;
    final facts = <Map<String, String>>[
      {'name': 'Exception', 'value': crash.exceptionType},
      {'name': 'Location', 'value': '${crash.culpritFile}:${crash.lineNumber}'},
      if (triage != null)
        {'name': 'Origin', 'value': triage.origin.name.toUpperCase()},
      if (triage?.suspectedEndpointOrField != null)
        {
          'name': 'Suspected Field/API',
          'value': triage!.suspectedEndpointOrField!
        },
      if (dispatchResult?.prCreated == true && dispatchResult?.prUrl != null)
        {'name': 'Pull Request', 'value': dispatchResult!.prUrl!},
      if (dispatchResult?.issueCreated == true &&
          dispatchResult?.issueUrl != null)
        {'name': 'Backend Ticket', 'value': dispatchResult!.issueUrl!},
      if (customStatusMessage != null)
        {'name': 'Status', 'value': customStatusMessage},
    ];

    final payload = {
      '@type': 'MessageCard',
      '@context': 'http://schema.org/extensions',
      'themeColor': isBackend ? 'F59E0B' : '10B981',
      'summary': 'CrashPilot Report: ${crash.exceptionType}',
      'sections': [
        {
          'activityTitle': isBackend
              ? '🚨 CrashPilot: Backend API / Payload Issue Detected'
              : '🚀 CrashPilot: Autonomous Self-Heal Report',
          'activitySubtitle': 'Crash ID: ${crash.id}',
          'facts': facts,
          'markdown': true,
        }
      ],
    };

    return _postJson(webhookUrl, payload);
  }

  Future<bool> _postJson(String url, Map<String, dynamic> body) async {
    try {
      final response = await _client.post(
        Uri.parse(url),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(body),
      );
      return response.statusCode >= 200 && response.statusCode < 300;
    } catch (_) {
      return false;
    }
  }
}
