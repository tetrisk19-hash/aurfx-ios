#!/bin/bash
# Test only (not part of the app): Apple's subject AI on the Big Buck Bunny test shots.
# Output: out/masks.gray.gz = every shot's 32 masks, 196x112, 8-bit, in shots.txt order; out/count.txt
set -e
cd "$(dirname "$0")/.."
mkdir -p work out
curl -sSL -A "AuraFX-test/1.0" -o work/bbb.webm "https://upload.wikimedia.org/wikipedia/commons/transcoded/c/c0/Big_Buck_Bunny_4K.webm/Big_Buck_Bunny_4K.webm.480p.vp9.webm"
: > out/count.txt
swiftc -O src/mask.swift -o work/mask
rm -f work/all.gray
while read key ss span lab; do
  fps=$(python3 -c "print(f'{32/$span:.4f}')")
  rm -rf work/f work/m; mkdir -p work/f
  ffmpeg -loglevel error -ss "$ss" -i work/bbb.webm -frames:v 32 -vf "fps=$fps" work/f/%03d.png
  work/mask work/f work/m > /dev/null
  n=$(ls work/m/*.pgm | wc -l | tr -d ' ')
  # pad to 32 with the last mask
  last=$(ls work/m/*.pgm | tail -1); i=$n
  while [ "$i" -lt 32 ]; do i=$((i+1)); cp "$last" "work/m/$(printf %03d $i).pgm"; done
  ffmpeg -loglevel error -i work/m/%03d.pgm -vf scale=196:112 -frames:v 32 -f rawvideo -pix_fmt gray - >> work/all.gray
  echo "$key $(awk '{print $2}' work/m/count.txt | tr '\n' ' ')" >> out/count.txt
  echo "$key done ($n frames)"
done < src/shots.txt
gzip -c work/all.gray > out/masks.gray.gz
ls -la out
