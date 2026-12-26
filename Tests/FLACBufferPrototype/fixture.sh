#!/bin/zsh
# Generate repeatable synthetic test audio; no microphone input is used.
set -eu
say -o /private/tmp/tf-prototype-speech.aiff 'Hello, this is a realistic conversation test. The microphone records the speaker, while the computer plays audio in the background. We want to keep the last few minutes without missing any important sounds. Some words are quiet, some are louder, and there are pauses.'
ffmpeg -hide_banner -loglevel error -y -stream_loop -1 -i /private/tmp/tf-prototype-speech.aiff -stream_loop -1 -i /System/Library/Sounds/Funk.aiff -f lavfi -i 'anoisesrc=color=pink:amplitude=0.012:sample_rate=48000:seed=42' -filter_complex '[0:a]aformat=sample_rates=48000:channel_layouts=mono,volume=0.8[v];[2:a]aformat=channel_layouts=mono[n];[v][n]amix=inputs=2:normalize=0[m];[1:a]aformat=sample_rates=48000:channel_layouts=stereo,volume=0.7[s];[m][s]amerge=inputs=2[a]' -map '[a]' -t 30 -c:a pcm_s16le /private/tmp/tf-prototype-fixture.wav
print /private/tmp/tf-prototype-fixture.wav
