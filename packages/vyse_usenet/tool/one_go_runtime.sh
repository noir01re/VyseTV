#!/usr/bin/env bash
# Checks a built iPhone or Apple TV app (its Runner.app folder) holds exactly ONE Go runtime, and
# that the torrent engine and the Usenet engine are both in it. Run by the ios and tvos jobs of
# .github/workflows/build.yml after the build.
#
# Each Go program carries its own runtime. Two in one app is not supported by Go: in 1.0.4 the
# Apple TV app linked two (the torrent engine's and the Usenet engine's) into its one program,
# where they shared the C helpers a runtime starts its threads with, and the app died at launch.
# Both engines are now one Go program (packages/vyse_usenet/apple).
#
#   bash one_go_runtime.sh <path to Runner.app>
set -euo pipefail

APP="${1:?give the path of Runner.app}"
runtimes=0
helpers=0
torrent=""
usenet=""
while IFS= read -r -d '' f; do
  # (Mach-O files only: the program and every framework's binary)
  case "$(file -b "$f")" in *Mach-O*) ;; *) continue ;; esac
  symbols="$(nm -a "$f" 2>/dev/null || true)"
  # (here-strings, not pipes: with pipefail, a grep that stops early fails the pipe on a long list)
  r=$(grep -c ' __rt0_arm64_ios_lib$' <<<"$symbols" || true)
  h=$(grep -c ' T _x_cgo_init$' <<<"$symbols" || true)
  if [ "$r" -gt 0 ] || [ "$h" -gt 0 ]; then
    echo "Go in ${f#"$APP/"}: $r runtime start(s), $h thread helper(s)"
  fi
  runtimes=$((runtimes + r))
  helpers=$((helpers + h))
  if grep -q ' T _TorrServerStart$' <<<"$symbols"; then torrent="${f#"$APP/"}"; fi
  if grep -q ' T _VyseUsenetStart$' <<<"$symbols"; then usenet="${f#"$APP/"}"; fi
done < <(find "$APP" -type f -print0)

echo "Go runtimes in the app: $runtimes (thread helpers: $helpers)"
echo "torrent engine: ${torrent:-MISSING}; Usenet engine: ${usenet:-MISSING}"
if [ "$runtimes" -ne 1 ] || [ "$helpers" -gt 1 ]; then
  echo "::error::The app must hold exactly one Go runtime (found $runtimes, with $helpers thread helpers): two crash it at launch. Both engines belong in one Go library (packages/vyse_usenet/apple)."
  exit 1
fi
if [ -n "$torrent" ]; then
  echo "::error::Unexpected torrent engine (_TorrServerStart) found in $torrent — must be absent on no-torrents."
  exit 1
fi
if [ -z "$usenet" ]; then
  echo "::error::Usenet engine (_VyseUsenetStart) is missing from the app."
  exit 1
fi
echo "One Go runtime, Usenet engine only in $usenet (no torrent engine)."
