# Cuts a film into shots (ffmpeg scene detection) and writes shots.txt lines: key ss span
import subprocess, sys, re, json
video=sys.argv[1]; name=sys.argv[2]
p=subprocess.run(['ffmpeg','-hide_banner','-i',video,'-vf',"select='gt(scene,0.32)',showinfo",'-an','-f','null','-'],capture_output=True,text=True)
cuts=[0.0]+[float(m) for m in re.findall(r'pts_time:([0-9.]+)',p.stderr)]
d=subprocess.run(['ffprobe','-v','error','-show_entries','format=duration','-of','csv=p=0',video],capture_output=True,text=True).stdout
cuts.append(float(d))
out=[]
for a,b in zip(cuts,cuts[1:]):
    if b-a<0.8: continue
    span=min(1.6,b-a-0.15)
    out.append(f"{name}@{a:.2f} {a+2/24:.3f} {span:.3f}")
# skip the credits (last 12% of the film) and keep at most 120 shots, spread out
n=int(len(out)*0.88); out=out[:n]
if len(out)>120: out=[out[int(i*len(out)/120)] for i in range(120)]
open('shots.txt','w').write('\n'.join(out)+'\n'); print(len(out),'shots')
