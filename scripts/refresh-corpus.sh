#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "usage: $0 <path-to-clz-checkout>" >&2
    exit 2
fi

repo_root=$(cd "$(dirname "$0")/.." && pwd)
clz_root=$(cd "$1" && pwd)
if [[ ! -d "$clz_root/.git" && ! -f "$clz_root/.git" ]]; then
    echo "not a clz git checkout: $clz_root" >&2
    exit 1
fi
if [[ -n $(git -C "$clz_root" status --porcelain --untracked-files=all) ]]; then
    echo "clz checkout must be clean so SOURCE names the copied contents" >&2
    exit 1
fi
for source_dir in src/clj test/clojure; do
    if [[ ! -d "$clz_root/$source_dir" ]]; then
        echo "missing clz directory: $source_dir" >&2
        exit 1
    fi
done

commit=$(git -C "$clz_root" rev-parse HEAD)
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
# From the commit, not the checkout, which may hold files that git ignores.
git -C "$clz_root" archive "$commit" src/clj test/clojure | tar -x -C "$staging"
count=$(find "$staging/src/clj" "$staging/test/clojure" -type f \( -name '*.clj' -o -name '*.cljc' \) | wc -l | tr -d ' ')
cat > "$staging/SOURCE" <<EOF
Repository: https://fg.jo/art/clz
Commit: $commit
Copied paths: src/clj, test/clojure
EOF
sed -E "s/(pub const FILES: usize = )[0-9]+;/\1$count;/" "$repo_root/test/corpus_lib.zig" > "$staging/corpus_lib.zig"

rm -rf "$repo_root/test/corpus/src/clj" "$repo_root/test/corpus/test/clojure"
mv "$staging/src/clj" "$repo_root/test/corpus/src/clj"
mv "$staging/test/clojure" "$repo_root/test/corpus/test/clojure"
mv "$staging/SOURCE" "$repo_root/test/corpus/SOURCE"
mv "$staging/corpus_lib.zig" "$repo_root/test/corpus_lib.zig"
echo "Corpus refreshed from art/clz $commit ($count files). Run zig build test and commit the diff."
