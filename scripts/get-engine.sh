#!/bin/bash
# Fetches the video engine that is built into the app: yt-dlp, which knows how YouTube and more than 1,000 other sites
# hide their videos, and QuickJS, which solves the puzzles on YouTube's pages.
#   get-engine.sh [folder]    the versions in Assets/Engine/versions.txt, each checked against its checksum
#   get-engine.sh --newest    writes the newest versions into that file. Worth doing before every release, because
#                             an old yt-dlp stops working within weeks
set -euo pipefail
cd "$(dirname "$0")/.."
LIST=Assets/Engine/versions.txt

if [ "${1:-}" = --newest ]; then
  : > "$LIST.new"
  add() { # name in the app, project, name on GitHub
    curl -fsSL "https://api.github.com/repos/$2/releases/latest" | python3 -Ic '
import json, sys
name, file = sys.argv[1:]; r = json.load(sys.stdin); a = next(a for a in r["assets"] if a["name"] == file)
assert a["digest"].startswith("sha256:")
print(name, r["tag_name"].lstrip("v"), a["browser_download_url"], a["digest"][7:])' "$1" "$3" >> "$LIST.new"
  }
  add yt-dlp.zip yt-dlp/yt-dlp yt-dlp_macos.zip
  add qjs-arm64 quickjs-ng/quickjs qjs-darwin-arm64
  add qjs-x86_64 quickjs-ng/quickjs qjs-darwin-x86_64
  mv "$LIST.new" "$LIST"
  # What they are made of, for the "Acknowledgements" in the app.
  tool="$(awk '$1=="yt-dlp.zip"{print $2}' "$LIST")"; engine="$(awk '$1=="qjs-arm64"{print $2}' "$LIST")"
  {
    echo "Downpour contains two separate programs that other people made, unchanged. Thank you."
    echo
    echo "yt-dlp $tool. The source is at https://github.com/yt-dlp/yt-dlp/tree/$tool"
    echo "Its own code is in the public domain (the Unlicense). The Mac version also contains parts under other licenses, some of them the GNU General Public License, version 3 or later, so as a whole it is under that license."
    echo
    echo "QuickJS-ng $engine. The source is at https://github.com/quickjs-ng/quickjs/tree/v$engine"
    echo
    for f in "yt-dlp/yt-dlp/$tool/LICENSE" "yt-dlp/yt-dlp/$tool/THIRD_PARTY_LICENSES.txt" "quickjs-ng/quickjs/v$engine/LICENSE"; do
      echo "================================================================ $f"; echo
      curl -fsSL "https://raw.githubusercontent.com/$f"; echo
    done
  } > Assets/Engine/Acknowledgements.txt
  cat "$LIST"; exit
fi

OUT="${1:-.build/engine}"; mkdir -p "$OUT"
while read -r name version url sum; do
  if [ ! -f "$OUT/$name" ] || ! echo "$sum  $OUT/$name" | shasum -a 256 -c - >/dev/null 2>&1; then
    echo "Fetching $name $version"
    curl -fL --progress-bar "$url" -o "$OUT/$name.part"
    echo "$sum  $OUT/$name.part" | shasum -a 256 -c - >/dev/null || { rm -f "$OUT/$name.part"; echo "$name isn't what it should be."; exit 1; }
    mv "$OUT/$name.part" "$OUT/$name"
  fi
done < "$LIST"
awk '$1=="yt-dlp.zip"{t=$2} $1=="qjs-arm64"{e=$2} END{printf "{\"tool\":\"%s\",\"engine\":\"%s\"}\n", t, e}' "$LIST" > "$OUT/versions.json"
