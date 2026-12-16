// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import WhisperKit

extension VoiceActivityDetector: AudioWindowDetector {
    func silenceMidpoint(in samples: ArraySlice<Float>) -> Int? {
        if let energy = self as? EnergyVAD {
            return AudioWindowReader.EnergyDetector(
                frameLength: energy.frameLengthSamples, overlap: energy.frameOverlapSamples,
                threshold: energy.energyThreshold
            ).silenceMidpoint(in: samples)
        }
        guard let silence = findLongestSilence(in: voiceActivity(in: Array(samples))) else { return nil }
        let center = silence.startIndex + (silence.endIndex - silence.startIndex) / 2
        return voiceActivityIndexToAudioSampleIndex(center)
    }
}
