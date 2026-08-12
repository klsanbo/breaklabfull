import 'package:breaklab/engine/breaklab_detection_engine.dart';
import 'package:breaklab/engine/engine_contract.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('detects two ordered transients from sample indexes', () {
    const sampleRateHz = 48000;
    final samples = List<int>.filled(sampleRateHz, 0);
    for (var index = 0; index < samples.length; index++) {
      samples[index] = (index % 17) - 8;
    }
    samples[9600] = 16000;
    samples[24000] = 22000;

    const engine = BreakLabDetectionEngine();
    final result = engine.detect(
      EngineInput(
        samples: samples,
        sampleRateHz: sampleRateHz,
        travelDistanceInches: 100,
      ),
    );

    expect(result.engineVersion, '0.1.0');
    expect(result.detectedPairValid, isTrue);
    expect(result.tipSampleIndex, 9600);
    expect(result.rackSampleIndex, 24000);
    expect(result.tipTimestampMs, 200);
    expect(result.rackTimestampMs, 500);
    expect(result.gapMs, 300);
    expect(result.grade, isNot(AccuracyGrade.unreliable));
    expect(result.speedMph, closeTo(18.94, 0.01));
    expect(result.gradeReasons, contains(startsWith('threshold_')));
  });

  test('failed detection returns unreliable with nullable speed fields', () {
    const engine = BreakLabDetectionEngine();
    final result = engine.detect(
      EngineInput(
        samples: List<int>.filled(48000, 0),
        sampleRateHz: 48000,
        travelDistanceInches: 100,
      ),
    );

    expect(result.engineVersion, '0.1.0');
    expect(result.detectedPairValid, isFalse);
    expect(result.grade, AccuracyGrade.unreliable);
    expect(result.tipTimestampMs, isNull);
    expect(result.rackTimestampMs, isNull);
    expect(result.gapMs, isNull);
    expect(result.speedMph, isNull);
    expect(result.confidence, 0);
  });

  test('quiet room preset can hear a softer ordered pair', () {
    const engine = BreakLabDetectionEngine();
    final samples = List<int>.filled(48000, 0);
    samples[9600] = 2600;
    samples[24000] = 3200;

    final normal = engine.detect(
      EngineInput(
        samples: samples,
        sampleRateHz: 48000,
        travelDistanceInches: 100,
      ),
    );
    final quietRoom = engine.detect(
      EngineInput(
        samples: samples,
        sampleRateHz: 48000,
        travelDistanceInches: 100,
        preset: SensitivityPreset.quietRoom,
      ),
    );

    expect(normal.detectedPairValid, isFalse);
    expect(quietRoom.detectedPairValid, isTrue);
    expect(quietRoom.speedMph, closeTo(18.94, 0.01));
  });
}
