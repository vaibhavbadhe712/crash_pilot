import 'package:meta/meta.dart';

/// Origin classification for a production crash.
enum IssueOrigin {
  frontend,
  backend,
  unknown;

  static IssueOrigin fromString(String? value) {
    switch (value?.toLowerCase().trim()) {
      case 'backend':
        return IssueOrigin.backend;
      case 'frontend':
        return IssueOrigin.frontend;
      default:
        return IssueOrigin.unknown;
    }
  }
}

/// Diagnostic result of classifying whether a crash originates in the Flutter
/// client or in a backend API / payload contract.
@immutable
class TriageClassification {
  final IssueOrigin origin;
  final double confidence;
  final String reason;
  final String? suspectedEndpointOrField;
  final List<String> signals;

  const TriageClassification({
    required this.origin,
    required this.confidence,
    required this.reason,
    this.suspectedEndpointOrField,
    this.signals = const [],
  });

  bool get isBackendIssue => origin == IssueOrigin.backend;

  Map<String, dynamic> toMap() => {
        'origin': origin.name,
        'confidence': confidence,
        'reason': reason,
        'suspectedEndpointOrField': suspectedEndpointOrField,
        'signals': signals,
      };

  factory TriageClassification.fromMap(Map<String, dynamic> map) =>
      TriageClassification(
        origin: IssueOrigin.fromString(map['origin'] as String?),
        confidence: (map['confidence'] as num?)?.toDouble() ?? 0.5,
        reason: map['reason'] as String? ?? '',
        suspectedEndpointOrField: map['suspectedEndpointOrField'] as String?,
        signals: (map['signals'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .toList() ??
            const [],
      );

  @override
  String toString() =>
      'TriageClassification(origin: ${origin.name}, confidence: ${confidence.toStringAsFixed(2)}, signals: $signals)';
}
