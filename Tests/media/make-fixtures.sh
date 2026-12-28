#!/bin/bash
# Makes small HLS and DASH streams with ffmpeg. Usage: make-fixtures.sh <folder>
set -euo pipefail
V="$1"; mkdir -p "$V"/{ts,enc,fmp4,dash,single,webm,vp9}; cd "$V"
ff() { ffmpeg -hide_banner -loglevel error -nostdin -y "$@"; }
SRC=(-f lavfi -i testsrc2=size=1280x720:rate=30:duration=24 -f lavfi -i sine=frequency=440:duration=24:sample_rate=48000)
ENC=(-c:v libx264 -preset ultrafast -bf 2 -g 60 -pix_fmt yuv420p -c:a aac -b:a 128k)
ff "${SRC[@]}" "${ENC[@]}" -b:v 4M src720.mp4 &
ff "${SRC[@]}" -vf scale=640:360 "${ENC[@]}" -b:v 1M src360.mp4 &
wait
ff -i src720.mp4 -map 0:v -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -row-mt 1 -g 60 -b:v 2M -an picture.webm # as its best qualities are
ff -i src720.mp4 -map 0:a -c:a libopus -b:a 96k sound.webm
ff -i src720.mp4 -map 0:v -c copy picture.mp4 # as YouTube has them: picture and sound apart
ff -i src720.mp4 -map 0:a -c copy sound.m4a
HLS=(-f hls -hls_time 2 -hls_playlist_type vod)

( cd ts # classic transport stream, two qualities
  for q in 720 360; do ff -i ../src$q.mp4 -c copy "${HLS[@]}" -hls_segment_filename "$q-%03d.ts" $q.m3u8; done
  cat > master.m3u8 <<M
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=4200000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2",FRAME-RATE=30
720.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=640x360,CODECS="avc1.64001e,mp4a.40.2"
360.m3u8
M
) &
( cd enc # the same, with the standard's AES-128 encryption
  openssl rand 16 > key.bin; printf 'key.bin\nkey.bin\n' > info
  ff -i ../src720.mp4 -c copy "${HLS[@]}" -hls_key_info_file info -hls_segment_filename "s%03d.ts" index.m3u8 ) &
( cd fmp4 # fragmented MP4 with separate sound
  ff -i ../src720.mp4 -map 0:v -c copy "${HLS[@]}" -hls_segment_type fmp4 -hls_fmp4_init_filename v-init.mp4 -hls_segment_filename "v%03d.m4s" v.m3u8
  ff -i ../src720.mp4 -map 0:a -c copy "${HLS[@]}" -hls_segment_type fmp4 -hls_fmp4_init_filename a-init.mp4 -hls_segment_filename "a%03d.m4s" a.m3u8
  cat > master.m3u8 <<M
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="a.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=4200000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2",AUDIO="aud"
v.m3u8
M
  awk '/TARGETDURATION/{print "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\",KEYFORMAT=\"com.apple.streamingkeydelivery\""}1' v.m3u8 > drm.m3u8
  grep -v -e ENDLIST -e PLAYLIST-TYPE v.m3u8 > live.m3u8 ) &
( cd dash && ff -i ../src720.mp4 -i ../src360.mp4 -map 0:v -map 1:v -map 0:a -c copy -f dash -seg_duration 2 -adaptation_sets "id=0,streams=v id=1,streams=a" manifest.mpd ) &
for d in "webm -i sound.webm -dash_segment_type webm" "vp9 -i sound.m4a -dash_segment_type mp4"; do # picture and sound apart, in WebM and in MP4
  set -- $d; ff -i picture.webm "${@:2:2}" -map 0:v -map 1:a -c copy -f dash "${@:4}" -seg_duration 2 -adaptation_sets "id=0,streams=v id=1,streams=a" "$1/manifest.mpd" &
  ff -i picture.webm "${@:2:2}" -map 0:v -map 1:a -c copy -f dash "${@:4}" -seg_duration 2 -single_file 1 -single_file_name "one-\$RepresentationID\$.${@: -1}" -adaptation_sets "id=0,streams=v id=1,streams=a" "$1/single.mpd" &
done
( cd single && ff -i ../src720.mp4 -map 0:v -map 0:a -c copy -f dash -seg_duration 2 -single_file 1 -adaptation_sets "id=0,streams=v id=1,streams=a" manifest.mpd ) &
wait
