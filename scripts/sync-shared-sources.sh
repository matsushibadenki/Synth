#!/bin/bash
set -euo pipefail

synth_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mode="${1:---check}"
if [[ "$mode" != --check && "$mode" != --sync ]] || [[ $# -gt 2 ]]; then
    echo "Usage: $0 [--check|--sync] [path-to-Spectral-Dynamics-Synthesis]" >&2
    exit 2
fi

sds_root="${2:-"$synth_root/../Spectral-Dynamics-Synthesis"}"
source_dir="$synth_root/Sources/SynthApp"
destination_dir="$sds_root/Studio/Sources/SynthApp"
shared_files=(StandaloneAudioRecovery.swift SampleLoop.swift SampleLoopPanel.swift AnalogOscillatorShape.swift MIDIInputState.swift MasterVolumeControl.swift)
changed_files=()

for file in "${shared_files[@]}"; do
    if [[ ! -f "$source_dir/$file" || ! -f "$destination_dir/$file" ]]; then
        echo "Missing shared source: $source_dir/$file or $destination_dir/$file" >&2
        exit 2
    fi
    if ! cmp -s "$source_dir/$file" "$destination_dir/$file"; then
        changed_files+=("$file")
    fi
done

if [[ ${#changed_files[@]} -eq 0 ]]; then
    echo "Shared sources are in sync."
    exit 0
fi

if [[ "$mode" == --check ]]; then
    printf 'Shared source differs: %s\n' "${changed_files[@]}" >&2
    exit 1
fi

# Check all destinations before writing any of them.
for file in "${changed_files[@]}"; do
    relative_path="Studio/Sources/SynthApp/$file"
    git -C "$sds_root" ls-files --error-unmatch -- "$relative_path" >/dev/null
    if [[ -n "$(git -C "$sds_root" status --porcelain -- "$relative_path")" ]]; then
        echo "Review local changes before syncing: $relative_path" >&2
        exit 2
    fi
done

for file in "${changed_files[@]}"; do
    cp "$source_dir/$file" "$destination_dir/$file"
    printf 'Updated %s\n' "$destination_dir/$file"
done
