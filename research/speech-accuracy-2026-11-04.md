# Speech accuracy: Apple and Parakeet

Research snapshot: 2026-11-04. WER is word-level substitutions, deletions, and insertions divided by reference word count; lower is better. The following are third-party measurements, not Timefold measurements.

| Test | Parakeet v3 WER | Apple SpeechAnalyzer WER | Method |
| --- | ---: | ---: | --- |
| Earnings-22 financial calls | 11.20% | 12.03% | [verliapp/stt-benchmark](https://github.com/verliapp/stt-benchmark), same test audio, Parakeet via MLX, 95% bootstrap confidence intervals and paired test |
| AMI meeting excerpts | 11.43% | 14.32% | [verliapp/stt-benchmark](https://github.com/verliapp/stt-benchmark), same segmented clips; AMI is in Parakeet training |
| AMI headset mixes | 26.72% | 29.24% | [AnySpeechRecognizer](https://github.com/mattt/AnySpeechRecognizer), four meetings (1.5 hours), file mode, M4 Max, macOS 27.0.1 |

For Earnings-22, the first benchmark reports 95% intervals of 10.71–11.74% for Parakeet and 11.52–12.56% for Apple; its paired comparison of the same clips estimates Apple's disadvantage at 0.5–1.2 percentage points. Earnings-22 is not listed in Parakeet's training data, whereas Apple's training data is undisclosed. The AMI evaluation favors a model trained on AMI; the first benchmark uses short segments while the second uses long headset mixes with different scoring, so their results must not be pooled. AnySpeechRecognizer notes that Parakeet can miss speech, especially with overlapping speakers.

Parakeet is consistently ahead on these datasets, but neither benchmark directly tests Timefold's microphone and system-audio tracks or establishes accuracy on any particular call. The first benchmark's Parakeet implementation is MLX, not Timefold's pinned FluidAudio Core ML build. A personal A/B test requires a manually verified reference and identical channel extraction for both engines.

For context, [FluidAudio's own benchmark](https://github.com/FluidInference/FluidAudio/blob/main/Documentation/Benchmarks.md) reports English results on FLEURS, a read-speech dataset, and model compilation timings on iPhones. Neither supplies a matched Apple-versus-Parakeet benchmark on this Mac. Keep setup/download, cached model loading, inference, memory, and end-to-end latency separate when measuring Timefold.
