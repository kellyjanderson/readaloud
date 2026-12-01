import MLX
import MLXAudioTTS
import MLXNN

/// Match the Python Voxtral preset model's affine quantization domains.
/// Swift's backbone names differ, but its text embedding, attention and MLP
/// projections map directly to Python's Mistral layers.
enum VoxtralFastQuantization {
    static func apply(
        to model: VoxtralTTSModel, progress: (Int, Int) -> Void
    ) throws -> [String] {
        let bits = VoxtralFastNativeProfile.bits
        let group = VoxtralFastNativeProfile.groupSize
        let leaves = model.leafModules().flattened()
        let expected = expectedLayers
        let eligible = Set(leaves.compactMap { (path, module) -> String? in
            guard path.hasPrefix("backbone.") || path.hasPrefix("acoustic_transformer."),
                  module is Quantizable, let weight = weight(of: module),
                  weight.dtype == .bfloat16, weight.dim(-1).isMultiple(of: group) else { return nil }
            return path
        })
        guard expected.count == VoxtralFastNativeProfile.layerCount, eligible == expected,
              !leaves.contains(where: { $0.1 is Quantized }) else {
            throw VoxtralWorkerError("The pinned Voxtral Fast quantization input layers do not match.")
        }

        // Perform and count evaluated conversions on the resident load task.
        // It checks cancellation between layers and discards partial results.
        var completed = 0
        progress(completed, expected.count)
        quantize(model: model, groupSize: group, bits: bits, mode: .affine,
                 filter: { path, _ in expected.contains(path) },
                 apply: { module, groupSize, bits, mode in
            guard !Task.isCancelled,
                  let converted = quantizeSingle(layer: module, groupSize: groupSize, bits: bits, mode: mode)
            else { return nil }
            eval(converted)
            completed += 1
            if completed.isMultiple(of: 16) || completed == expected.count {
                progress(completed, expected.count)
            }
            return converted
        })
        try Task.checkCancellation()

        let converted = model.leafModules().flattened().compactMap { path, module in
            (module as? Quantized).map { (path, $0) }
        }
        guard completed == expected.count, Set(converted.map(\.0)) == expected,
              converted.allSatisfy({ _, module in
                  module.groupSize == group && module.bits == bits && module.mode == .affine &&
                      weight(of: module)?.dtype == .uint32
              }) else {
            throw VoxtralWorkerError("Voxtral Fast could not install the complete affine 4-bit layer set.")
        }
        return expected.sorted()
    }

    private static func weight(of module: Module) -> MLXArray? {
        if let linear = module as? Linear { return linear.weight }
        return (module as? Embedding)?.weight
    }

    private static let expectedLayers: Set<String> = {
        let projections = ["attention.wq", "attention.wk", "attention.wv", "attention.wo",
                           "feed_forward.w1", "feed_forward.w2", "feed_forward.w3"]
        var paths: Set<String> = ["backbone.embed_tokens", "acoustic_transformer.llm_projection",
                                  "acoustic_transformer.time_projection", "acoustic_transformer.semantic_codebook_output",
                                  "acoustic_transformer.acoustic_codebook_output"]
        for (domain, count) in [("backbone", 26), ("acoustic_transformer", 3)] {
            for index in 0..<count {
                paths.formUnion(projections.map { "\(domain).layers.\(index).\($0)" })
            }
        }
        return paths
    }()
}
