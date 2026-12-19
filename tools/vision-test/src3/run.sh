#!/bin/bash
# Test only (not the app). One clip video: download, cut into shots, per shot 32 frames -> Apple subject masks + depth.
set -e
url="$1"; name="$2"
here=$(cd "$(dirname "$0")" && pwd); cd "$here"
mkdir -p work out/"$name"
yt-dlp -q -f "bv*[height<=480][ext=mp4]/bv*[height<=480]/b[height<=480]" -o "work/film.%(ext)s" "$url"
film=$(ls work/film.* | head -1)
python3 shots.py "$film" "$name"
swiftc -O ../src/mask.swift -o work/mask
curl -sSL -o vda_s.onnx https://huggingface.co/looplj/video-depth-anything-small-onnx/resolve/main/video-depth-anything-small-dynamic-fp32.onnx
while read key ss span; do
  fps=$(python3 -c "print(f'{32/$span:.4f}')")
  rm -rf work/f work/m; mkdir -p work/f
  ffmpeg -loglevel error -ss "$ss" -i "$film" -frames:v 32 -vf "fps=$fps,scale=640:-2" work/f/%03d.png
  work/mask work/f work/m > /dev/null || true
  python3 measure.py "$key" work/f work/m out/"$name" || echo "fail $key"
done < shots.txt
rm -rf work
wc -l out/"$name"/feats.jsonl
