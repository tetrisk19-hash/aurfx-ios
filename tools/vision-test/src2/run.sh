#!/bin/bash
# Test only (not the app). One film: download, cut into shots, then per shot 32 frames -> Apple subject masks + depth.
set -e
url="$1"; name="$2"
here=$(cd "$(dirname "$0")" && pwd); cd "$here"
mkdir -p work out/"$name"
curl -sSL -A "AuraFX-zoomtest/1.0" -o work/film.webm "$url"
python3 shots.py work/film.webm "$name"
swiftc -O ../src/mask.swift -o work/mask
curl -sSL -o vda_s.onnx https://huggingface.co/looplj/video-depth-anything-small-onnx/resolve/main/video-depth-anything-small-dynamic-fp32.onnx
while read key ss span; do
  fps=$(python3 -c "print(f'{32/$span:.4f}')")
  rm -rf work/f work/m; mkdir -p work/f
  ffmpeg -loglevel error -ss "$ss" -i work/film.webm -frames:v 32 -vf "fps=$fps,scale=640:-2" work/f/%03d.png
  work/mask work/f work/m > /dev/null || true
  python3 measure.py "$key" work/f work/m out/"$name" || echo "fail $key"
done < shots.txt
ls out/"$name" | head; wc -l out/"$name"/feats.jsonl
