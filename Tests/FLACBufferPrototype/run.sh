#!/bin/zsh
# Throwaway benchmark: run.sh MODE MINUTES FIXTURE.wav
set -eu
here=${0:A:h}
root=${here:h:h}
mkdir -p /private/tmp/tf-prototype-module-cache
clang -O3 -I/opt/homebrew/include -c "$here/Buffer.c" -o /private/tmp/tf-prototype-buffer.o
swiftc -O -module-cache-path /private/tmp/tf-prototype-module-cache "$here/Benchmark.swift" "$root/Sources/Replay/SegmentStore.swift" /private/tmp/tf-prototype-buffer.o -L/opt/homebrew/lib -lavcodec -lavutil -o /private/tmp/tf-prototype-benchmark
exec /private/tmp/tf-prototype-benchmark "$@"
