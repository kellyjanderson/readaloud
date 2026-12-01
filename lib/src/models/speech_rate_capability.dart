/// Reader-facing rate paths that have been traced for an offered engine.
/// An undeclared engine retains its existing rate control.
final class SpeechRateCapability {
  const SpeechRateCapability._({
    required this.minimumModelRate,
    required this.maximumModelRate,
    required this.hasPitchPreservingListeningSpeed,
    required this.bakesModelRateIntoExport,
  });

  static const kokoro = SpeechRateCapability._(
    minimumModelRate: 0.7,
    maximumModelRate: 1.4,
    hasPitchPreservingListeningSpeed: false,
    bakesModelRateIntoExport: true,
  );

  static SpeechRateCapability? forEngine(String engineId) =>
      engineId == 'kokoro' ? kokoro : null;

  final double minimumModelRate;
  final double maximumModelRate;
  final bool hasPitchPreservingListeningSpeed;
  final bool bakesModelRateIntoExport;
}
