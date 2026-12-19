import 'package:crash_pilot/crash_pilot.dart';
import 'package:test/test.dart';

void main() {
  group('DomainLogicGuard (Silent-Fallback & Behavioral Assertion Guard)', () {
    final proteinCrash = CrashReport(
      id: 'cp_protein_1',
      exceptionType: 'Null check operator used on a null value',
      exceptionMessage: '',
      culpritFile: 'lib/domain/nutrition_calculator.dart',
      lineNumber: 3,
      columnNumber: 12,
      culpritMember: 'NutritionCalculator.calculateProteinTarget',
      stackFrames: const [],
      rawStackTrace: '',
      timestamp: DateTime(2026, 12, 2),
    );

    final proteinAst = DartAstAnalyzer.analyzeSource(
      source: '''
class NutritionCalculator {
  double calculateProteinTarget(double? weightKg) {
    return weightKg! * 1.8;
  }
}
''',
      filePath: 'lib/domain/nutrition_calculator.dart',
      line: 3,
    );

    test('detects pure calculation function as pure domain logic', () {
      expect(
        DomainLogicGuard.isPureDomainLogic(
          crash: proteinCrash,
          astContext: proteinAst,
        ),
        isTrue,
      );
    });

    test('does NOT flag fromJson or UI build methods as pure domain logic', () {
      final modelCrash = CrashReport(
        id: 'cp_model_1',
        exceptionType: 'TypeError',
        exceptionMessage: '',
        culpritFile: 'lib/feature/orders/model/order_model.dart',
        lineNumber: 5,
        columnNumber: 10,
        culpritMember: 'OrderModel.fromJson',
        stackFrames: const [],
        rawStackTrace: '',
        timestamp: DateTime(2026, 12, 2),
      );

      final modelAst = DartAstAnalyzer.analyzeSource(
        source: '''
class OrderModel {
  factory OrderModel.fromJson(Map<String, dynamic> json) {
    return OrderModel();
  }
}
''',
        filePath: 'lib/feature/orders/model/order_model.dart',
        line: 3,
      );

      expect(
        DomainLogicGuard.isPureDomainLogic(
          crash: modelCrash,
          astContext: modelAst,
        ),
        isFalse,
      );
    });

    test('rejects silent ?? 0 fallback in pure calculation function', () {
      const badPatch = PatchResult(
        explanation: 'Added ?? 0 fallback',
        culpritFile: 'lib/domain/nutrition_calculator.dart',
        originalSnippet: 'return weightKg! * 1.8;',
        replacementSnippet: 'return (weightKg ?? 0) * 1.8;',
        regressionTestCode: '''
import 'package:test/test.dart';
void main() {
  test('does not crash', () {
    expect(() => NutritionCalculator().calculateProteinTarget(null), returnsNormally);
  });
}
''',
        regressionTestPath: 'test/domain/nutrition_calculator_test.dart',
      );

      final rejection = DomainLogicGuard.validatePatchAndTest(
        crash: proteinCrash,
        astContext: proteinAst,
        patch: badPatch,
      );

      expect(rejection, isNotNull);
      expect(rejection, contains('SilentFallbackGuard Rejected'));
    });

    test('rejects trivial returnsNormally test without value/error assertion',
        () {
      const trivialTestPatch = PatchResult(
        explanation: 'Throws ArgumentError on null weight',
        culpritFile: 'lib/domain/nutrition_calculator.dart',
        originalSnippet: 'return weightKg! * 1.8;',
        replacementSnippet:
            "if (weightKg == null) throw ArgumentError.notNull('weightKg');\nreturn weightKg * 1.8;",
        regressionTestCode: '''
import 'package:test/test.dart';
void main() {
  test('trivial test', () {
    expect(true, isTrue);
  });
}
''',
        regressionTestPath: 'test/domain/nutrition_calculator_test.dart',
      );

      final rejection = DomainLogicGuard.validatePatchAndTest(
        crash: proteinCrash,
        astContext: proteinAst,
        patch: trivialTestPatch,
      );

      expect(rejection, isNotNull);
      expect(rejection, contains('BehavioralAssertionGuard Rejected'));
    });

    test('accepts root-cause validation fix with real domain value assertions',
        () {
      const goodPatch = PatchResult(
        explanation: 'Validates weightKg and preserves exact calculation',
        culpritFile: 'lib/domain/nutrition_calculator.dart',
        originalSnippet: 'return weightKg! * 1.8;',
        replacementSnippet:
            "if (weightKg == null || weightKg <= 0) throw ArgumentError.value(weightKg, 'weightKg');\nreturn weightKg * 1.8;",
        regressionTestCode: '''
import 'package:test/test.dart';
void main() {
  test('computes exact protein target and rejects null weight', () {
    expect(NutritionCalculator().calculateProteinTarget(70), closeTo(126.0, 0.01));
    expect(() => NutritionCalculator().calculateProteinTarget(null), throwsArgumentError);
  });
}
''',
        regressionTestPath: 'test/domain/nutrition_calculator_test.dart',
      );

      final rejection = DomainLogicGuard.validatePatchAndTest(
        crash: proteinCrash,
        astContext: proteinAst,
        patch: goodPatch,
      );

      expect(rejection, isNull);
    });
  });
}
