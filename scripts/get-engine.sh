#!/bin/bash
# Fetches the video engine that is built into the app: yt-dlp, which knows how YouTube and more than 1,000 other
# sites hide their videos. (Its helper for YouTube's puzzles, QuickJS, is built from the source in Vendor/quickjs.)
#   get-engine.sh [folder]     the version in Assets/Engine/versions.txt, checked against its checksum
#   get-engine.sh --sources    also its source, which has to be offered together with it (see docs/publishing.md)
#   get-engine.sh --newest     writes the newest version into that file. Worth doing before every release, because
#                              an old yt-dlp stops working within weeks
set -euo pipefail
cd "$(dirname "$0")/.."
LIST=Assets/Engine/versions.txt

if [ "${1:-}" = --newest ]; then
  : > "$LIST.new"
  curl -fsSL "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest" | python3 -Ic '
import json, sys
r = json.load(sys.stdin)
for name, file in ("yt-dlp.zip", "yt-dlp_macos.zip"), ("yt-dlp-source.tar.gz", "yt-dlp.tar.gz"):
    a = next(a for a in r["assets"] if a["name"] == file)
    assert a["digest"].startswith("sha256:")
    print(name, r["tag_name"], a["browser_download_url"], a["digest"][7:])' >> "$LIST.new"
  tool="$(awk '$1=="yt-dlp.zip"{print $2}' "$LIST.new")"
  text() { curl -fsSL "$1"; }
  # The one part of it that is under the GPL.
  mutagen="$(text "https://raw.githubusercontent.com/yt-dlp/yt-dlp/$tool/THIRD_PARTY_LICENSES.txt" | sed -n 's/.*mutagen[ -]\([0-9][0-9.]*[0-9]\).*/\1/p' | head -1)"
  mutagen="${mutagen:-$(text https://pypi.org/pypi/mutagen/json | python3 -Ic 'import json, sys; print(json.load(sys.stdin)["info"]["version"])')}"
  text "https://pypi.org/pypi/mutagen/$mutagen/json" | python3 -Ic '
import json, sys
f = next(u for u in json.load(sys.stdin)["urls"] if u["packagetype"] == "sdist")
print("mutagen-source.tar.gz", sys.argv[1], f["url"], f["digests"]["sha256"])' "$mutagen" >> "$LIST.new"
  mv "$LIST.new" "$LIST"

  # What people have to be told, shown in the app under "Acknowledgements".
  part() { printf '\n\n================================================================\n%s\n================================================================\n\n' "$1"; }
  {
    echo "Downpour contains two programs that other people made. Thank you."
    echo
    echo "yt-dlp $tool finds the videos on YouTube and many other sites. It is a separate program, which Downpour starts when it needs it, unchanged apart from a signature for macOS. Its own code is in the public domain (the Unlicense). The version for the Mac also contains parts under other licenses. One of them, mutagen $mutagen, is under the GNU General Public License, version 2 or later, so that this version of yt-dlp as a whole is under the GNU General Public License, version 3 or later."
    echo
    echo "You can get the complete source of yt-dlp and of mutagen from the page that Downpour came from: https://github.com/useronezero/downpour/releases (yt-dlp-source.tar.gz and mutagen-source.tar.gz). It is also at https://github.com/yt-dlp/yt-dlp/tree/$tool and https://github.com/quodlibet/mutagen."
    echo
    echo "QuickJS-ng solves the puzzles on YouTube's pages. Its source is part of Downpour's own, in Vendor/quickjs."
    echo
    echo "The licenses follow, in full."
    part "QuickJS-ng"; cat Vendor/quickjs/LICENSE
    part "yt-dlp"; text "https://raw.githubusercontent.com/yt-dlp/yt-dlp/$tool/LICENSE"
    part "GNU General Public License, version 3 (yt-dlp for the Mac as a whole)"; text https://www.gnu.org/licenses/gpl-3.0.txt
    part "GNU General Public License, version 2 (mutagen)"; text https://www.gnu.org/licenses/old-licenses/gpl-2.0.txt
    part "mimalloc (inside yt-dlp's copy of Python)"; text https://raw.githubusercontent.com/microsoft/mimalloc/main/LICENSE
    part "Everything else inside yt-dlp"; text "https://raw.githubusercontent.com/yt-dlp/yt-dlp/$tool/THIRD_PARTY_LICENSES.txt"
  } > Assets/Engine/Acknowledgements.txt
  cat "$LIST"; exit
fi

WANTED='$1 == "yt-dlp.zip"'
if [ "${1:-}" = --sources ]; then WANTED=1; shift; fi
OUT="${1:-.build/engine}"; mkdir -p "$OUT"
awk "$WANTED" "$LIST" | while read -r name version url sum; do
  if [ ! -f "$OUT/$name" ] || ! echo "$sum  $OUT/$name" | shasum -a 256 -c - >/dev/null 2>&1; then
    echo "Fetching $name $version"
    curl -fL --progress-bar "$url" -o "$OUT/$name.part"
    echo "$sum  $OUT/$name.part" | shasum -a 256 -c - >/dev/null || { rm -f "$OUT/$name.part"; echo "$name isn't what it should be."; exit 1; }
    mv "$OUT/$name.part" "$OUT/$name"
  fi
done
awk '$1 == "yt-dlp.zip" { printf "{\"tool\":\"%s\"}\n", $2 }' "$LIST" > "$OUT/versions.json"
