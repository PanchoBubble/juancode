#!/bin/zsh
# ./try.sh <design.fig> — opens a COPY of the design in the canvas; closing the window stops everything.
set -e
src=${1:?usage: ./try.sh path/to/design.fig}
src=${src:A}
shift
cd "${0:A:h}"
port=${PORT:-4391}
dir=$(mktemp -d)
srv=
trap '[[ -n $srv ]] && kill $srv 2>/dev/null; rm -rf "$dir"' EXIT INT TERM
[[ -d node_modules ]] || pnpm install --ignore-workspace
[[ -d dist ]] || node_modules/.bin/vite build --logLevel error
swiftc -O host/main.swift -o "$dir/host"
cp "$src" "$dir/${src:t}"
SPIKE_ORIGINAL="$src" node --import tsx server/index.ts "$dir/${src:t}" $port &
srv=$!
# SPIKE_TEST=1 in the environment enables the crash and disk-change test routes
for i in {1..150}; do curl -sf 127.0.0.1:$port/api/doc >/dev/null && break; sleep 0.2; done
print "\nWatch an agent work:  node ${PWD}/agent.mjs   (in another terminal)\n"
"$dir/host" http://127.0.0.1:$port "$@"
