import 'dart:math' as math;

import 'engine_contract.dart';

/// Deterministic transient detector ported from BreakLab Tester v0.1.0.
///
/// It finds candidate impact transients from immutable PCM samples, chooses an
/// ordered cue-tip/rack pair inside plausible break-speed bounds, and stamps
/// every result with the frozen engine version.
class BreakLabDetectionEngine implements BreakLabEngine {
  const BreakLabDetectionEngine();

  @override
  String get version => '0.1.0';

  @override
  EngineResult detect(EngineInput input) {
    if (input.samples.isEmpty ||
        input.sampleRateHz <= 0 ||
        input.travelDistanceInches <= 0) {
      return _failed(const ['empty_or_invalid_audio']);
    }

    final settings = _DetectionSettings.forPreset(input.preset);
    final envelope = _buildEnvelope(input.samples, input.sampleRateHz);
    if (envelope.isEmpty) {
      return _failed(const ['empty_envelope']);
    }

    final noiseFloor = _percentile(
      envelope.map((entry) => entry.amplitude).toList(),
      settings.noisePercentile,
    );
    final threshold = math.max(
      settings.minPeakAmplitude,
      noiseFloor * settings.thresholdMultiplier,
    );
    final candidates = _findCandidates(
      envelope: envelope,
      settings: settings,
      threshold: threshold,
      sampleRateHz: input.sampleRateHz,
    );

    if (candidates.length < 2) {
      return _failed([
        'not_enough_transients',
        'threshold_${threshold.toStringAsFixed(4)}',
      ]);
    }

    final pair = _choosePair(
      candidates: candidates,
      settings: settings,
      travelDistanceInches: input.travelDistanceInches,
      sampleRateHz: input.sampleRateHz,
    );
    if (pair == null || pair.rack.sampleIndex <= pair.tip.sampleIndex) {
      return _failed(const ['no_valid_ordered_sound_pair']);
    }

    final gapSamples = pair.rack.sampleIndex - pair.tip.sampleIndex;
    final gapMs = _sampleIndexToMilliseconds(
      sampleIndex: gapSamples,
      sampleRateHz: input.sampleRateHz,
    );
    final confidence = pair.confidence.clamp(0.0, 1.0);
    if (confidence < 0.35) {
      return _failed(const ['low_pair_confidence']);
    }

    return EngineResult(
      engineVersion: version,
      grade: _gradeForPair(pair),
      detectedPairValid: true,
      tipSampleIndex: pair.tip.sampleIndex,
      rackSampleIndex: pair.rack.sampleIndex,
      tipTimestampMs: _sampleIndexToMilliseconds(
        sampleIndex: pair.tip.sampleIndex,
        sampleRateHz: input.sampleRateHz,
      ),
      rackTimestampMs: _sampleIndexToMilliseconds(
        sampleIndex: pair.rack.sampleIndex,
        sampleRateHz: input.sampleRateHz,
      ),
      gapMs: gapMs,
      speedMph: speedMph(
        travelDistanceInches: input.travelDistanceInches,
        gapMs: gapMs,
      ),
      confidence: confidence,
      gradeReasons: [
        'threshold_${threshold.toStringAsFixed(4)}',
        'noise_${noiseFloor.toStringAsFixed(4)}',
        'tip_sharpness_${pair.tip.sharpness.toStringAsFixed(2)}',
        'rack_sharpness_${pair.rack.sharpness.toStringAsFixed(2)}',
        'gap_plausibility_${pair.gapPlausibility.toStringAsFixed(2)}',
      ],
    );
  }

  EngineResult _failed(List<String> gradeReasons) => EngineResult(
        engineVersion: version,
        grade: AccuracyGrade.unreliable,
        detectedPairValid: false,
        confidence: 0,
        gradeReasons: gradeReasons,
      );

  List<_EnvelopePoint> _buildEnvelope(List<int> samples, int sampleRateHz) {
    final samplesPerBucket = math.max(1, sampleRateHz ~/ 1000);
    final bucketCount = (samples.length / samplesPerBucket).ceil();
    final envelope = <_EnvelopePoint>[];

    for (var bucket = 0; bucket < bucketCount; bucket++) {
      final start = bucket * samplesPerBucket;
      final end = math.min(start + samplesPerBucket, samples.length);
      var peak = 0;
      var peakIndex = start;
      for (var index = start; index < end; index++) {
        final amplitude = samples[index].abs();
        if (amplitude > peak) {
          peak = amplitude;
          peakIndex = index;
        }
      }
      envelope.add(
        _EnvelopePoint(sampleIndex: peakIndex, amplitude: peak / 32768.0),
      );
    }
    return envelope;
  }

  List<_TransientCandidate> _findCandidates({
    required List<_EnvelopePoint> envelope,
    required _DetectionSettings settings,
    required double threshold,
    required int sampleRateHz,
  }) {
    final raw = <_TransientCandidate>[];
    final sharpnessWindow = math.max(1, settings.sharpnessWindowMs);

    for (var index = 1; index < envelope.length - 1; index++) {
      final point = envelope[index];
      if (point.amplitude < threshold ||
          point.amplitude < envelope[index - 1].amplitude ||
          point.amplitude < envelope[index + 1].amplitude) {
        continue;
      }

      final noiseStart = math.max(0, index - sharpnessWindow);
      var precedingAverage = 0.0;
      for (var noiseIndex = noiseStart; noiseIndex < index; noiseIndex++) {
        precedingAverage += envelope[noiseIndex].amplitude;
      }
      precedingAverage /= math.max(1, index - noiseStart);
      final sharpness = point.amplitude / math.max(0.002, precedingAverage);
      final amplitudeScore =
          (point.amplitude / math.max(threshold, 0.001)).clamp(0.0, 3.0) / 3.0;
      final sharpnessScore = (sharpness / 8.0).clamp(0.0, 1.0);
      raw.add(
        _TransientCandidate(
          sampleIndex: point.sampleIndex,
          amplitude: point.amplitude,
          sharpness: sharpness,
          score: amplitudeScore * 0.55 + sharpnessScore * 0.45,
        ),
      );
    }

    raw.sort((a, b) => b.score.compareTo(a.score));
    final minDistanceSamples =
        (settings.minPeakSeparationMs * sampleRateHz / 1000).round();
    final selected = <_TransientCandidate>[];
    for (final candidate in raw) {
      final tooClose = selected.any(
        (existing) =>
            (existing.sampleIndex - candidate.sampleIndex).abs() <
            minDistanceSamples,
      );
      if (!tooClose) {
        selected.add(candidate);
      }
    }
    selected.sort((a, b) => a.sampleIndex.compareTo(b.sampleIndex));
    return selected;
  }

  _DetectedPair? _choosePair({
    required List<_TransientCandidate> candidates,
    required _DetectionSettings settings,
    required double travelDistanceInches,
    required int sampleRateHz,
  }) {
    final distanceFeet = travelDistanceInches / 12.0;
    final minGapSeconds = distanceFeet / (settings.maxSpeedMph / 0.6818181818);
    final maxGapSeconds = distanceFeet / (settings.minSpeedMph / 0.6818181818);
    final minGapSamples = math.max(1, (minGapSeconds * sampleRateHz).round());
    final maxGapSamples = math.max(
      minGapSamples + 1,
      (maxGapSeconds * sampleRateHz).round(),
    );

    _DetectedPair? best;
    for (var tipIndex = 0; tipIndex < candidates.length; tipIndex++) {
      for (var rackIndex = tipIndex + 1;
          rackIndex < candidates.length;
          rackIndex++) {
        final tip = candidates[tipIndex];
        final rack = candidates[rackIndex];
        final gap = rack.sampleIndex - tip.sampleIndex;
        if (gap < minGapSamples || gap > maxGapSamples) {
          continue;
        }
        final gapCenter = (minGapSamples + maxGapSamples) / 2.0;
        final gapRange = math.max(1.0, (maxGapSamples - minGapSamples) / 2.0);
        final gapPlausibility =
            (1.0 - ((gap - gapCenter).abs() / gapRange)).clamp(0.0, 1.0);
        final confidence =
            (tip.score * 0.35 + rack.score * 0.45 + gapPlausibility * 0.20)
                .clamp(0.0, 1.0);
        final pair = _DetectedPair(
          tip: tip,
          rack: rack,
          confidence: confidence,
          gapPlausibility: gapPlausibility,
        );
        if (best == null || pair.confidence > best.confidence) {
          best = pair;
        }
      }
    }
    return best;
  }

  AccuracyGrade _gradeForPair(_DetectedPair pair) {
    final minSharpness = math.min(pair.tip.sharpness, pair.rack.sharpness);
    final minAmplitude = math.min(pair.tip.amplitude, pair.rack.amplitude);
    if (pair.confidence >= 0.86 &&
        minSharpness >= 5.5 &&
        minAmplitude >= 0.16) {
      return AccuracyGrade.excellent;
    }
    if (pair.confidence >= 0.72 &&
        minSharpness >= 3.5 &&
        minAmplitude >= 0.09) {
      return AccuracyGrade.target;
    }
    if (pair.confidence >= 0.50) {
      return AccuracyGrade.fallback;
    }
    return AccuracyGrade.unreliable;
  }

  double _percentile(List<double> values, double percentile) {
    if (values.isEmpty) {
      return 0;
    }
    values.sort();
    final index = (percentile.clamp(0.0, 1.0) * (values.length - 1)).round();
    return values[index];
  }

  double _sampleIndexToMilliseconds({
    required int sampleIndex,
    required int sampleRateHz,
  }) {
    if (sampleRateHz <= 0) {
      return 0;
    }
    return sampleIndex * 1000.0 / sampleRateHz;
  }
}

class _DetectionSettings {
  const _DetectionSettings({
    required this.thresholdMultiplier,
    required this.minPeakAmplitude,
    required this.minPeakSeparationMs,
    required this.sharpnessWindowMs,
    required this.noisePercentile,
    required this.minSpeedMph,
    required this.maxSpeedMph,
  });

  factory _DetectionSettings.forPreset(SensitivityPreset preset) {
    return switch (preset) {
      SensitivityPreset.loudRoom => const _DetectionSettings(
          thresholdMultiplier: 8.0,
          minPeakAmplitude: 0.14,
          minPeakSeparationMs: 22,
          sharpnessWindowMs: 12,
          noisePercentile: 0.35,
          minSpeedMph: 4,
          maxSpeedMph: 45,
        ),
      SensitivityPreset.normal => const _DetectionSettings(
          thresholdMultiplier: 5.8,
          minPeakAmplitude: 0.09,
          minPeakSeparationMs: 16,
          sharpnessWindowMs: 10,
          noisePercentile: 0.35,
          minSpeedMph: 4,
          maxSpeedMph: 45,
        ),
      SensitivityPreset.quietRoom => const _DetectionSettings(
          thresholdMultiplier: 4.2,
          minPeakAmplitude: 0.055,
          minPeakSeparationMs: 10,
          sharpnessWindowMs: 8,
          noisePercentile: 0.30,
          minSpeedMph: 4,
          maxSpeedMph: 50,
        ),
    };
  }

  final double thresholdMultiplier;
  final double minPeakAmplitude;
  final int minPeakSeparationMs;
  final int sharpnessWindowMs;
  final double noisePercentile;
  final double minSpeedMph;
  final double maxSpeedMph;
}

class _EnvelopePoint {
  const _EnvelopePoint({required this.sampleIndex, required this.amplitude});

  final int sampleIndex;
  final double amplitude;
}

class _TransientCandidate {
  const _TransientCandidate({
    required this.sampleIndex,
    required this.amplitude,
    required this.sharpness,
    required this.score,
  });

  final int sampleIndex;
  final double amplitude;
  final double sharpness;
  final double score;
}

class _DetectedPair {
  const _DetectedPair({
    required this.tip,
    required this.rack,
    required this.confidence,
    required this.gapPlausibility,
  });

  final _TransientCandidate tip;
  final _TransientCandidate rack;
  final double confidence;
  final double gapPlausibility;
}
