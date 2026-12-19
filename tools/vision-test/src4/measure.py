# Per shot: depth (Video Depth Anything Small, ONNX) on 32 frames + Apple's subject masks (from mask.swift)
# -> per-frame numbers (small JSON) + a thumbnail strip (first / middle / last frame) for labelling.
import onnxruntime as ort, numpy as np, json, sys, os, glob
from PIL import Image
sess=ort.InferenceSession('vda_s.onnx')
mean=np.array([0.485,0.456,0.406],np.float32); std=np.array([0.229,0.224,0.225],np.float32)
key=sys.argv[1]; fdir=sys.argv[2]; mdir=sys.argv[3]; out=sys.argv[4]
fs=sorted(glob.glob(fdir+'/*.png'))
fr=[np.asarray(Image.open(f).convert('RGB').resize((392,224),Image.BILINEAR)) for f in fs]
while len(fr)<32: fr.append(fr[-1])
fr=np.stack(fr[:32])
x=((fr.astype(np.float32)/255.-mean)/std).transpose(0,3,1,2)[None]
d=sess.run(None,{'frames':x})[0][0][:, ::2, ::2]
ms=[]
for f in fs[:32]:
    pg=os.path.join(mdir,os.path.basename(f).replace('.png','.pgm'))
    ms.append(np.asarray(Image.open(pg).resize((196,112),Image.BILINEAR))>128 if os.path.exists(pg) else np.zeros((112,196),bool))
while len(ms)<32: ms.append(ms[-1])
small=fr[:, ::2, ::2].astype(np.float32)
rec=dict(key=key,n=len(fs),top=[],med=[],sub=[],area=[],edge=[],diff=[0.0],near=[])
th=np.percentile(d[:3].mean(0),80)
for t in range(32):
    f=d[t]; m=ms[t]
    rec['top'].append(float(np.mean(np.sort(f.ravel())[-int(0.15*f.size):])))
    rec['med'].append(float(np.median(f)))
    rec['sub'].append(float(np.median(f[m])) if m.sum()>20 else None)
    rec['area'].append(float(m.mean()))
    rec['edge'].append(bool(m[0].any() or m[-1].any() or m[:,0].any() or m[:,-1].any()))
    rec['near'].append(float((f>th).mean()))
    if t: rec['diff'].append(float(np.abs(small[t].mean(2)-small[t-1].mean(2)).mean()))
with open(out+'/feats.jsonl','a') as fo: fo.write(json.dumps(rec)+'\n')
# thumbnails: first, middle, last, 160x90 each
th_=[Image.fromarray(fr[i]).resize((160,90)) for i in (0,15,31)]
sheet=Image.new('RGB',(480,90)); [sheet.paste(im,(160*j,0)) for j,im in enumerate(th_)]
os.makedirs(out+'/thumbs',exist_ok=True); sheet.save(out+f"/thumbs/{key.replace('/','_')}.jpg",quality=80)
