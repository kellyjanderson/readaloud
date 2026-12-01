import MLX
import MLXAudioCore

extension Qwen3TTSModel {
    /// Feeds SDK PCM to the owning task synchronously so pipe backpressure and
    /// cancellation share the same inference lifetime. No buffered SDK stream.
    public func renderReadAloudReference(
        text: String, audio: MaterializedArray, transcript: String,
        language: String, maxTokens: Int,
        onAudio: @escaping (MaterializedArray) -> Void
    ) throws -> Int {
        let conditioning = try prepareReferenceConditioning(refAudio: audio, refText: transcript, language: language)
        let settings = defaultGenerationParameters
        var generated = 0
        _ = try generateVoiceDesign(
            text: text, instruct: nil, language: language,
            conditioning: conditioning, refAudio: nil, refText: nil,
            temperature: settings.temperature, topK: settings.topK, topP: settings.topP,
            repetitionPenalty: settings.repetitionPenalty ?? 1.05, minP: settings.minP,
            maxTokens: maxTokens, streamingInterval: 0.5,
            onInfo: { generated = $0.generationTokenCount }, onAudioChunk: onAudio
        )
        return generated
    }
}
