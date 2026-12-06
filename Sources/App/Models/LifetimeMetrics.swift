import Foundation

/// Persistent inference totals accumulated from completed ds4-server requests.
///
/// The average speeds are derived from the accumulated token counts and elapsed
/// processing time, which makes them weighted by the amount of work completed.
struct LifetimeMetrics: Codable, Equatable {
    var prefilledTokenCount: Int64 = 0
    var generatedTokenCount: Int64 = 0
    private(set) var timedPrefilledTokenCount: Int64 = 0
    private(set) var timedGeneratedTokenCount: Int64 = 0
    var prefillDurationSeconds: Double = 0
    var generationDurationSeconds: Double = 0

    var averagePrefillTokensPerSecond: Double? {
        average(tokens: timedPrefilledTokenCount, duration: prefillDurationSeconds)
    }

    var averageGenerationTokensPerSecond: Double? {
        average(tokens: timedGeneratedTokenCount, duration: generationDurationSeconds)
    }

    mutating func addPrefill(tokens: Int64, duration: Double?) {
        guard tokens > 0 else { return }
        prefilledTokenCount += tokens
        guard let duration, duration.isFinite, duration > 0 else { return }

        let updatedDuration = prefillDurationSeconds + duration
        guard prefillDurationSeconds.isFinite, updatedDuration.isFinite else { return }
        timedPrefilledTokenCount += tokens
        prefillDurationSeconds = updatedDuration
    }

    mutating func addGeneration(tokens: Int64, duration: Double?) {
        guard tokens > 0 else { return }
        generatedTokenCount += tokens
        guard let duration, duration.isFinite, duration > 0 else { return }

        let updatedDuration = generationDurationSeconds + duration
        guard generationDurationSeconds.isFinite, updatedDuration.isFinite else { return }
        timedGeneratedTokenCount += tokens
        generationDurationSeconds = updatedDuration
    }

    private func average(tokens: Int64, duration: Double) -> Double? {
        guard tokens > 0, duration.isFinite, duration > 0 else { return nil }
        return Double(tokens) / duration
    }

    private enum CodingKeys: String, CodingKey {
        case prefilledTokenCount
        case generatedTokenCount
        case timedPrefilledTokenCount
        case timedGeneratedTokenCount
        case prefillDurationSeconds
        case generationDurationSeconds
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        prefilledTokenCount = Self.nonNegativeCount(
            try container.decodeIfPresent(Int64.self, forKey: .prefilledTokenCount)
        )
        generatedTokenCount = Self.nonNegativeCount(
            try container.decodeIfPresent(Int64.self, forKey: .generatedTokenCount)
        )
        prefillDurationSeconds = Self.finiteNonNegativeDuration(
            try container.decodeIfPresent(Double.self, forKey: .prefillDurationSeconds)
        )
        generationDurationSeconds = Self.finiteNonNegativeDuration(
            try container.decodeIfPresent(Double.self, forKey: .generationDurationSeconds)
        )

        // The timed-token fields were added after the original on-disk format.
        // For legacy files, only treat the accumulated tokens as timed when a
        // valid duration exists; otherwise an untimed/corrupt total must not
        // poison a future average.
        let legacyPrefillTokens = prefillDurationSeconds > 0 ? prefilledTokenCount : 0
        let legacyGenerationTokens = generationDurationSeconds > 0 ? generatedTokenCount : 0
        timedPrefilledTokenCount = Self.clampedTimedCount(
            try container.decodeIfPresent(Int64.self, forKey: .timedPrefilledTokenCount),
            fallback: legacyPrefillTokens,
            total: prefilledTokenCount,
            hasDuration: prefillDurationSeconds > 0
        )
        timedGeneratedTokenCount = Self.clampedTimedCount(
            try container.decodeIfPresent(Int64.self, forKey: .timedGeneratedTokenCount),
            fallback: legacyGenerationTokens,
            total: generatedTokenCount,
            hasDuration: generationDurationSeconds > 0
        )
    }

    private static func nonNegativeCount(_ value: Int64?) -> Int64 {
        guard let value, value >= 0 else { return 0 }
        return value
    }

    private static func finiteNonNegativeDuration(_ value: Double?) -> Double {
        guard let value, value.isFinite, value >= 0 else { return 0 }
        return value
    }

    private static func clampedTimedCount(
        _ value: Int64?,
        fallback: Int64,
        total: Int64,
        hasDuration: Bool
    ) -> Int64 {
        guard hasDuration else { return 0 }
        let count = nonNegativeCount(value ?? fallback)
        return min(count, total)
    }
}
