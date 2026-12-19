# Finds free Blender open movies on Wikimedia Commons and prints a JSON list [{name, url}] (480p transcodes).
import json, sys, time, urllib.request, urllib.parse
UA={'User-Agent':'AuraFX-zoomtest/1.0 (research; github actions)'}
def api(**p):
    p.update(format='json')
    for i in range(5):
        try:
            r=urllib.request.urlopen(urllib.request.Request('https://commons.wikimedia.org/w/api.php?'+urllib.parse.urlencode(p),headers=UA),timeout=30)
            return json.load(r)
        except Exception as e:
            print('retry',e,file=sys.stderr); time.sleep(10*(i+1))
    return {}
want=['Sintel','Spring Blender open movie','Elephants Dream','Cosmos Laundromat','Caminandes','Agent 327','Sprite Fright','Coffee Run Blender','Charge Blender open movie','Wing It Blender']
seen={}; out=[]
for q in want:
    r=api(action='query',list='search',srnamespace=6,srlimit=10,srsearch=q+' filetype:video')
    for s in r.get('query',{}).get('search',[]):
        t=s['title']
        if t in seen: continue
        seen[t]=1
        v=api(action='query',titles=t,prop='videoinfo',viprop='derivatives|url|size|mediatype',format='json')
        for pg in v.get('query',{}).get('pages',{}).values():
            vi=(pg.get('videoinfo') or [{}])[0]
            dur=vi.get('duration') or 0
            ders=vi.get('derivatives',[])
            pick=[d for d in ders if '480p' in d.get('transcodekey','') and d['type'].startswith('video/webm')] or [d for d in ders if '360p' in d.get('transcodekey','')]
            if pick and 90<dur<1500:
                out.append(dict(name=t[5:],url=pick[0]['src'],dur=dur)); print(t,dur,file=sys.stderr)
        time.sleep(2)
        if len([o for o in out if q.split()[0].lower() in o['name'].lower()])>=1: break
    time.sleep(3)
# one file per film (the first match), at most 8
films=[]; keys=set()
for o in out:
    k=o['name'].split()[0].lower().strip('-_')
    if k in keys: continue
    keys.add(k); films.append(o)
print(json.dumps(films[:8]))
# rerun
