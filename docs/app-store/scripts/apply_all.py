import json,sys,subprocess,glob,os
# Usage: VER=<appStoreVersion id> INFO=<editable appInfo id> python3 apply_all.py [locale ...]
# Defaults are the 1.1.0 objects. Needs `source ~/.asc/ascenv.sh` when the keychain is locked to an older asc. Get new ones from `asc versions list` and `asc app-info list`.
APP=os.environ.get("APP","6838232599"); VER=os.environ.get("VER","8be08aed-8f55-47c1-96aa-2be7f2e4a401"); INFO=os.environ.get("INFO","6b3577b3-52cc-4bb1-a4bb-78f717166a8a")
MD=os.path.dirname(os.path.abspath(sys.argv[0]))+"/../metadata"
SUP="https://github.com/afahmi1/hermes-mobile/issues"; MKT="https://github.com/afahmi1/hermes-mobile"
def run(a):
    r=subprocess.run(["asc"]+a+["--output","json"],capture_output=True,text=True)
    return r.returncode==0,(r.stderr or r.stdout).strip().replace("\n"," ")[:260]
locs=sys.argv[1:] or ["en-US"]+sorted(os.path.basename(p)[:-5] for p in glob.glob(MD+"/locales/*.json"))
def path(loc): return f"{MD}/en-US.json" if loc=="en-US" else f"{MD}/locales/{loc}.json"
for loc in locs:
    d=json.load(open(path(loc)))
    ok1,m1=run(["localizations","create","--version",VER,"--locale",loc,"--if-exists","update","--description",d["description"],"--keywords",d["keywords"],"--promotional-text",d["promotionalText"],"--whats-new",d["whatsNew"],"--support-url",SUP,"--marketing-url",MKT])
    ok2,m2=run(["localizations","update","--type","app-info","--app",APP,"--app-info",INFO,"--locale",loc,"--name",d["name"],"--subtitle",d["subtitle"]])
    print(loc,"version:",'OK' if ok1 else 'FAIL '+m1,"| info:",'OK' if ok2 else 'FAIL '+m2, "| kwbytes",len(d["keywords"].encode()),flush=True)
