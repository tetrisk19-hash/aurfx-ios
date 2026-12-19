#!/bin/bash
# Test only (not the app): the user's clip, as 32-frame test windows (windows.mp4, 32 frames per shot in shots.txt order)
# -> Apple subject masks + depth numbers per shot.
set -e
here=$(cd "$(dirname "$0")" && pwd); cd "$here"
mkdir -p work/all out/u0
ffmpeg -loglevel error -i windows.mp4 work/all/%05d.png
swiftc -O ../src/mask.swift -o work/mask
curl -sSL -o vda_s.onnx https://huggingface.co/looplj/video-depth-anything-small-onnx/resolve/main/video-depth-anything-small-dynamic-fp32.onnx
i=0
while read key ss span; do
  rm -rf work/f work/m; mkdir -p work/f
  for j in $(seq 1 32); do cp work/all/$(printf %05d $((i*32+j))).png work/f/$(printf %03d $j).png; done
  work/mask work/f work/m > /dev/null || true
  python3 measure.py "$key" work/f work/m out/u0 || echo "fail $key"
  i=$((i+1))
done < shots.txt
rm -rf out/u0/thumbs work
wc -l out/u0/feats.jsonl
