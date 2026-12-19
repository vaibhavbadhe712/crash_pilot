import '../ast/ast_context.dart';
import '../models/crash_report.dart';
import '../models/issue_triage.dart';

/// Classifies whether a production crash originates from the Flutter client
/// (frontend) or from a backend API / JSON payload contract violation.
class IssueClassifier {
  /// Analyzes [crash] and its repo-wide [astContext] to determine [IssueOrigin].
  static TriageClassification classify({
    required CrashReport crash,
    required AstContext astContext,
  }) {
    final signals = <String>[];
    var backendScore = 0.0;

    final combinedTraceText = [
      crash.exceptionType,
      crash.exceptionMessage,
      crash.culpritFile,
      crash.culpritMember,
      crash.rawStackTrace,
      ...crash.breadcrumbs,
    ].join('\n').toLowerCase();

    final combinedCodeText = [
      astContext.targetLineSource,
      astContext.methodSource,
      ...astContext.relatedFiles.map((r) => '${r.filePath}\n${r.snippet}'),
    ].join('\n');
    final lowerCode = combinedCodeText.toLowerCase();

    // 1. Server 5xx / HTTP failure signals
    if (RegExp(r'\b(500|502|503|504)\b').hasMatch(combinedTraceText) ||
        combinedTraceText.contains('internal server error') ||
        combinedTraceText.contains('bad gateway') ||
        combinedTraceText.contains('service unavailable')) {
      backendScore += 0.55;
      signals.add('server_5xx_error');
    }

    // 2. JSON / FormatException / Malformed API response signals
    if (crash.exceptionType.toLowerCase().contains('formatexception') &&
        (combinedTraceText.contains('json') ||
            combinedTraceText.contains('unexpected character') ||
            lowerCode.contains('jsondecode') ||
            lowerCode.contains('response.body'))) {
      backendScore += 0.55;
      signals.add('malformed_json_response');
    }

    // 3. JSON / Map deserialization null or type mismatch
    final isNullOrTypeError =
        combinedTraceText.contains('null check operator') ||
            combinedTraceText.contains("type 'null' is not a subtype") ||
            combinedTraceText.contains('is not a subtype of type');

    final isParsingContext = crash.culpritMember
            .toLowerCase()
            .contains('fromjson') ||
        crash.culpritMember.toLowerCase().contains('frommap') ||
        astContext.enclosingMethod?.toLowerCase() == 'fromjson' ||
        astContext.enclosingMethod?.toLowerCase() == 'frommap' ||
        RegExp(r"""(json|map|data|body|payload)\s*\[\s*['"][^'"]+['"]\s*\]""")
            .hasMatch(astContext.methodSource);

    if (isNullOrTypeError && isParsingContext) {
      backendScore += 0.6;
      signals.add('json_payload_null_or_type_mismatch');
    }

    // 4. Data-layer / Repository / API Service file involvement
    final fileLower = crash.culpritFile.toLowerCase();
    final isDataLayerFile = fileLower.contains('model') ||
        fileLower.contains('dto') ||
        fileLower.contains('repository') ||
        fileLower.contains('service') ||
        fileLower.contains('api') ||
        fileLower.contains('datasource');

    if (isDataLayerFile && (isNullOrTypeError || isParsingContext)) {
      backendScore += 0.25;
      signals.add('data_layer_origin');
    }

    // Extract suspected JSON key or API endpoint if present (prioritize exact crash line)
    final suspected = _extractSuspectedEndpointOrField(
      targetLine: astContext.targetLineSource,
      code: combinedCodeText,
      trace: '${crash.exceptionMessage}\n${crash.breadcrumbs.join('\n')}',
    );

    final confidence = backendScore.clamp(0.0, 0.99);
    if (confidence >= 0.50) {
      return TriageClassification(
        origin: IssueOrigin.backend,
        confidence: confidence,
        reason:
            'Crash occurred during API response / JSON payload handling (${signals.join(', ')}). '
            'Client should apply a minimal defensive fallback while the backend team fixes the payload contract.',
        suspectedEndpointOrField: suspected,
        signals: signals,
      );
    }

    return TriageClassification(
      origin: IssueOrigin.frontend,
      confidence: (1.0 - confidence).clamp(0.5, 0.95),
      reason:
          'Crash originates in Flutter client UI/state logic without backend payload mismatch signals.',
      signals: const ['client_logic_or_ui_state'],
    );
  }

  /// Combines deterministic heuristic classification with optional AI classification.
  static TriageClassification mergeWithAi({
    required TriageClassification heuristic,
    IssueOrigin? aiOrigin,
    String? aiBackendDetails,
  }) {
    if (aiOrigin == null || aiOrigin == IssueOrigin.unknown) {
      return heuristic;
    }

    if (aiOrigin == IssueOrigin.backend &&
        heuristic.origin != IssueOrigin.backend) {
      return TriageClassification(
        origin: IssueOrigin.backend,
        confidence: 0.85,
        reason: aiBackendDetails?.isNotEmpty == true
            ? aiBackendDetails!
            : 'AI root-cause analysis identified a backend API/payload contract issue.',
        suspectedEndpointOrField: heuristic.suspectedEndpointOrField,
        signals: [...heuristic.signals, 'ai_confirmed_backend'],
      );
    }

    if (aiOrigin == IssueOrigin.backend &&
        heuristic.origin == IssueOrigin.backend &&
        aiBackendDetails != null &&
        aiBackendDetails.isNotEmpty) {
      return TriageClassification(
        origin: IssueOrigin.backend,
        confidence: 0.95,
        reason: aiBackendDetails,
        suspectedEndpointOrField: heuristic.suspectedEndpointOrField,
        signals: [...heuristic.signals, 'ai_confirmed_backend'],
      );
    }

    return heuristic;
  }

  static String? _extractSuspectedEndpointOrField({
    required String targetLine,
    required String code,
    required String trace,
  }) {
    final parts = <String>[];

    final fieldRegex = RegExp(
      r"""(?:json|map|data|body|payload)\s*\[\s*['"]([^'"]+)['"]\s*\]""",
    );
    final fieldMatch =
        fieldRegex.firstMatch(targetLine) ?? fieldRegex.firstMatch(code);
    if (fieldMatch != null) {
      parts.add("field '${fieldMatch.group(1)}'");
    }

    final endpointMatch = RegExp(r"""(?:https?://[^\s'"]+|/api/[^\s'"]+)""")
        .firstMatch('$code\n$trace');
    if (endpointMatch != null) {
      parts.add('endpoint ${endpointMatch.group(0)}');
    }

    return parts.isEmpty ? null : parts.join(' at ');
  }
}
