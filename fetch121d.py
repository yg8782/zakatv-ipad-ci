#!/usr/bin/env python3
import json, os, re, subprocess, sys, urllib.request, urllib.error
REPO = "yg8782/zakatv-ipad-ci"
WF = "build-intel.yml"
OUT = "dl-121c"
def token():
    u = subprocess.run(["git", "remote", "get-url", "origin"], capture_output=True, text=True).stdout.strip()
    m = re.match(r"https://[^:]*:([^@]*)@", u); t = m.group(1)
    return t.split(":", 1)[1] if t.startswith("x-access-token:") else t
def api(path, tok):
    req = urllib.request.Request("https://api.github.com"+path, headers={"Authorization":"Bearer "+tok,"Accept":"application/vnd.github+json"})
    with urllib.request.urlopen(req, timeout=60) as r: return json.loads(r.read())
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k): return None
tok = token()
runs = api(f"/repos/{REPO}/actions/workflows/{WF}/runs?per_page=3", tok)["workflow_runs"]
run = [x for x in runs if x["head_sha"].startswith("ed192c93")] or runs[:1]
run = run[0]
print("run", run["id"], run["head_sha"][:8], run["status"], run.get("conclusion"), flush=True)
arts = api(f"/repos/{REPO}/actions/runs/{run['id']}/artifacts", tok)["artifacts"]
a = arts[0]
print("artifact", a["name"], a["size_in_bytes"], "expired", a.get("expired"), flush=True)
url = f"https://api.github.com/repos/{REPO}/actions/artifacts/{a['id']}/zip"
req = urllib.request.Request(url, headers={"Authorization":"Bearer "+tok})
op = urllib.request.build_opener(NoRedirect)
try:
    rr = op.open(req, timeout=60); loc = rr.headers.get("Location")
except urllib.error.HTTPError as e:
    loc = e.headers.get("Location")
print("loc ok", bool(loc), flush=True)
z = os.path.join(OUT, "artifact.zip")
subprocess.run(["aria2c","-c","-x8","-s8","--allow-overwrite=true","--auto-file-renaming=false","-d",OUT,"-o","artifact.zip",loc], check=False)
print("zip", os.path.getsize(z), flush=True)
import zipfile
with zipfile.ZipFile(z) as zf:
    print("testzip", zf.testzip(), zf.namelist()[:6], flush=True)
    zf.extractall(OUT)
