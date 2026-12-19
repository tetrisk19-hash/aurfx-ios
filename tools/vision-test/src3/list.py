# Test only: finds official anime clips on YouTube (yt-dlp search) -> JSON list [{name, url}]
import json, subprocess, sys
qs=["Jujutsu Kaisen official clip","Demon Slayer official clip","Chainsaw Man official clip","Solo Leveling official clip",
    "One Punch Man official clip","My Hero Academia official clip","Attack on Titan official clip","Frieren official clip",
    "Dandadan official clip","Spy x Family official clip"]
out=[]
for q in qs:
    r=subprocess.run(['yt-dlp','--flat-playlist','-j',f'ytsearch4:{q}'],capture_output=True,text=True)
    if r.returncode: print(q,r.stderr[-300:],file=sys.stderr)
    for l in r.stdout.splitlines():
        v=json.loads(l); d=v.get('duration') or 0
        if 60<d<600:
            out.append(dict(name=v.get('title','')[:60],url=f"https://www.youtube.com/watch?v={v['id']}")); break
print(json.dumps(out[:10]))
