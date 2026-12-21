# The build, archive and installer checks use the same platform selection.
release_targets=()
release_binaries=()
while read -ra entry; do
    release_targets+=(-p "${entry[0]}")
    release_binaries+=("${entry[@]:1}")
done < "$(dirname "${BASH_SOURCE[0]}")/release-binaries"
for binary in "${release_binaries[@]}"; do
    release_targets+=(--bin "$binary")
done
