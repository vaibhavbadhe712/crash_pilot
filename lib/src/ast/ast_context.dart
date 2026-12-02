import 'package:meta/meta.dart';

/// Represents a related file in the repo-wide call chain or dependency graph
/// (e.g., BLoC/Cubit, Repository, Service, or Data Model).
@immutable
class RelatedFileContext {
  final String filePath;
  final String relation;
  final String? member;
  final int? lineNumber;
  final String snippet;

  const RelatedFileContext({
    required this.filePath,
    required this.relation,
    this.member,
    this.lineNumber,
    required this.snippet,
  });

  Map<String, dynamic> toMap() => {
        'filePath': filePath,
        'relation': relation,
        'member': member,
        'lineNumber': lineNumber,
        'snippet': snippet,
      };
}

/// Context extracted from the Dart Abstract Syntax Tree (AST) around a crash site.
@immutable
class AstContext {
  final String filePath;
  final int targetLine;
  final int targetColumn;
  final String targetLineSource;
  final String? enclosingClass;
  final String? enclosingMethod;
  final String nodeType;
  final String methodSource;
  final int methodStartLine;
  final int methodEndLine;
  final String? associatedTestFile;
  final List<String> surroundingLines;
  final List<RelatedFileContext> relatedFiles;

  const AstContext({
    required this.filePath,
    required this.targetLine,
    required this.targetColumn,
    required this.targetLineSource,
    this.enclosingClass,
    this.enclosingMethod,
    required this.nodeType,
    required this.methodSource,
    required this.methodStartLine,
    required this.methodEndLine,
    this.associatedTestFile,
    this.surroundingLines = const [],
    this.relatedFiles = const [],
  });

  AstContext copyWith({
    List<RelatedFileContext>? relatedFiles,
  }) =>
      AstContext(
        filePath: filePath,
        targetLine: targetLine,
        targetColumn: targetColumn,
        targetLineSource: targetLineSource,
        enclosingClass: enclosingClass,
        enclosingMethod: enclosingMethod,
        nodeType: nodeType,
        methodSource: methodSource,
        methodStartLine: methodStartLine,
        methodEndLine: methodEndLine,
        associatedTestFile: associatedTestFile,
        surroundingLines: surroundingLines,
        relatedFiles: relatedFiles ?? this.relatedFiles,
      );

  Map<String, dynamic> toMap() => {
        'filePath': filePath,
        'targetLine': targetLine,
        'targetColumn': targetColumn,
        'targetLineSource': targetLineSource,
        'enclosingClass': enclosingClass,
        'enclosingMethod': enclosingMethod,
        'nodeType': nodeType,
        'methodSource': methodSource,
        'methodStartLine': methodStartLine,
        'methodEndLine': methodEndLine,
        'associatedTestFile': associatedTestFile,
        'surroundingLines': surroundingLines,
        'relatedFiles': relatedFiles.map((f) => f.toMap()).toList(),
      };

  @override
  String toString() =>
      'AstContext(file: $filePath:$targetLine, class: $enclosingClass, method: $enclosingMethod, node: $nodeType)';
}
