import '../ast/ast_context.dart';
import '../models/crash_report.dart';
import '../models/patch_result.dart';

/// Guards pure calculation / business-logic functions against silent dummy
/// fallbacks (e.g. `?? 0` or `return 0;`) that hide crashes behind wrong numbers,
/// and enforces behavioral value assertions in generated regression tests.
class DomainLogicGuard {
  static final _uiOrModelPathHints = [
    'widget',
    'screen',
    'page',
    'dialog',
    'sheet',
    'card',
    'model',
    'dto',
  ];

  static final _domainKeywords = [
    'calc',
    'compute',
    'math',
    'formula',
    'target',
    'trend',
    'score',
    'price',
    'total',
    'discount',
    'tax',
    'emi',
    'rate',
    'domain',
    'usecase',
    'validator',
  ];

  /// Returns `true` if the crash site appears to be a pure domain / calculation
  /// function rather than UI rendering or JSON deserialization.
  static bool isPureDomainLogic({
    required CrashReport crash,
    required AstContext astContext,
  }) {
    final fileLower = crash.culpritFile.toLowerCase();
    final memberLower =
        '${astContext.enclosingClass ?? ''} ${astContext.enclosingMethod ?? crash.culpritMember}'
            .toLowerCase();

    if (memberLower.contains('fromjson') ||
        memberLower.contains('frommap') ||
        memberLower.contains('tojson') ||
        memberLower.contains('build')) {
      return false;
    }

    if (_uiOrModelPathHints.any((h) => fileLower.contains(h))) {
      return false;
    }

    final trimmedMethod = astContext.methodSource.trimLeft();
    final hasNumericOrBoolReturn = RegExp(
      r'^(?:static\s+)?(?:Future<\s*)?(?:int|double|num|bool)\b',
    ).hasMatch(trimmedMethod);

    final hasDomainKeyword = _domainKeywords
        .any((k) => fileLower.contains(k) || memberLower.contains(k));

    return hasNumericOrBoolReturn || hasDomainKeyword;
  }

  /// Validates [patch] and its regression test:
  /// 1. Always enforces Fail-Closed security rules (rejects `?? true` and empty `catch` blocks).
  /// 2. When [isPureDomainLogic] is true, rejects silent dummy fallbacks (`?? 0`, `return 0;`)
  ///    and enforces behavioral value assertions in generated tests.
  static String? validatePatchAndTest({
    required CrashReport crash,
    required AstContext astContext,
    required PatchResult patch,
  }) {
    final original = patch.originalSnippet;
    final replacement = patch.replacementSnippet;

    // 0a. Fail-Closed Security Check: never fail-open with `?? true`
    final failOpenPattern = RegExp(r'\?\?\s*true\b');
    if (failOpenPattern.hasMatch(replacement) &&
        !failOpenPattern.hasMatch(original)) {
      return 'FailClosedGuard Rejected: Never fail-open with `?? true`. '
          'A null permission, auth, or safety check must fail closed or throw.';
    }

    // 0b. Fail-Closed Security Check: never swallow exceptions in an empty catch block
    final emptyCatchPattern = RegExp(
      r'catch\s*\([^)]*\)\s*\{\s*(?://[^\n]*\s*)*\}',
    );
    if (emptyCatchPattern.hasMatch(replacement) &&
        !emptyCatchPattern.hasMatch(original)) {
      return 'FailClosedGuard Rejected: Never swallow exceptions in an empty `catch` block. '
          'Rethrow, handle explicitly, or log/surface a typed error.';
    }

    if (!isPureDomainLogic(crash: crash, astContext: astContext)) {
      return null;
    }

    // 1. Reject newly introduced silent dummy fallbacks (`?? 0`, `?? 0.0`, `return 0;`)
    final silentFallbackPattern = RegExp(
      r'(\?\?\s*0(?:\.0+)?\b|\?\?\s*false\b|\breturn\s+0(?:\.0+)?\s*;)',
    );
    if (silentFallbackPattern.hasMatch(replacement) &&
        !silentFallbackPattern.hasMatch(original)) {
      return 'SilentFallbackGuard Rejected: Do not mask a crash in pure calculation/domain logic '
          'with a dummy fallback (`?? 0`, `?? 0.0`, `return 0;`). That turns a crash into a silent '
          'wrong number on screen. Fix the root cause or validate inputs with a typed ArgumentError/StateError.';
    }

    // 2. Enforce behavioral value/error assertion in the regression test
    final testCode = patch.regressionTestCode;
    final hasRealAssertion = RegExp(
      r'expect\s*\([^;]*(?:equals|closeTo|greaterThan|lessThan|throwsArgumentError|throwsStateError|throwsException|throwsA|isA<)',
    ).hasMatch(testCode);

    final isTrivialTest = testCode.contains('expect(true, isTrue)') ||
        (!hasRealAssertion && testCode.contains('returnsNormally'));

    if (testCode.trim().isNotEmpty && (!hasRealAssertion || isTrivialTest)) {
      return 'BehavioralAssertionGuard Rejected: For pure domain/calculation logic, the regression '
          'test MUST assert the exact expected return value (using equals/closeTo) or expected '
          'typed ArgumentError/StateError — not just `returnsNormally` or `expect(true, isTrue)`.';
    }

    return null;
  }
}
