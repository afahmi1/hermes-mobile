import json,re,sys,os
D=os.path.dirname(os.path.abspath(__file__))+"/../metadata"
en=json.load(open(f"{D}/en-US.json"))
seen=set(w.lower() for w in re.split(r"[,\s:]+",en["name"]+" "+en["subtitle"]+" "+en["keywords"]) if w)
seen|={"iphone","on","aiapp","assistantapp","remotecontrol","pair"}
POOL=["vibecoding","mcp","computer","laptop","desktop","agentic","devops","homelab","opensource","developer","prompt","sysadmin","shell","cli","server","approve",
"chatbot","macos","notify","secure","private","scheduler","monitor","codegen","companion","command","console",
"headless","daemon","vps","python","script","task","job","queue","stream","inbox","steer","model","research",
"operator","orchestrator","autonomous","runner","multiagent","gateway","dashboard","api","webhook","logs","uptime",
"status","engineer","programmer","deploy","git","local","offline","windows","control","ops","approval","notification","swarm","memory","reasoning","subagent"]
LOCS=["es-MX","pt-BR","fr-FR","ko","ru","vi","ar-SA","zh-Hans","zh-Hant"]
out={}
for loc in LOCS:
    d=json.load(open(f"{D}/locales/{loc}.json"))
    keep=[]
    for t in d["keywords"].split(","):
        t=t.strip()
        if not t: continue
        if t.lower() in seen: continue
        keep.append(t); seen.add(t.lower())
    for p in POOL:
        if p in seen: continue
        cand=",".join(keep+[p])
        if len(cand)<=100: keep.append(p); seen.add(p)
    kw=",".join(keep); assert len(kw)<=100
    out[loc]=kw; print(loc,len(kw),kw)
if "--write" in sys.argv:
    for loc,kw in out.items():
        p=f"{D}/locales/{loc}.json"; d=json.load(open(p)); d["keywords"]=kw; json.dump(d,open(p,"w"),ensure_ascii=False,indent=2)
