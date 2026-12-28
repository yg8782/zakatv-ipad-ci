#!/usr/bin/env python3
"""等 118c 云端编译 → 取产物（API 直连会 401：先拿 302 的 Location 再裸下）。"""
import json, os, re, subprocess, sys, time, urllib.request

REPO = "yg8782/zakatv-ipad-ci"
WF = "build-intel.yml"
OUT = "dl-118c"


def token():
    u = subprocess.run(["git", "remote", "get-url", "origin"], capture_output=True, text=True).stdout.strip()
    m = re.match(r"https://[^:]*:([^@]*)@", u)
    t = m.group(1)
    return t.split(":", 1)[1] if t.startswith("x-access-token:") else t


def api(path, tok):
    req = urllib.request.Request("https://api.github.com" + path,
                                 headers={"Authorization": "Bearer " + tok,
                                          "Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read())


def main():
    tok = token()
    runs = api(f"/repos/{REPO}/actions/workflows/{WF}/runs?per_page=3", tok)["workflow_runs"]
    run = runs[0]
    print("run", run["id"], run["head_sha"][:8], run["status"], run.get("conclusion"), flush=True)
    t0 = time.time()
    while run["status"] != "completed":
        if time.time() - t0 > 55 * 60:
            print("TIMEOUT"); return 1
        time.sleep(30)
        run = api(f"/repos/{REPO}/actions/workflows/{WF}/runs?per_page=1", tok)["workflow_runs"][0]
        print(f"{int(time.time()-t0)}s", run["status"], run.get("conclusion"), flush=True)
    if run.get("conclusion") != "success":
        print("BUILD_FAILED", run["conclusion"]); return 2
    arts = api(f"/repos/{REPO}/actions/runs/{run['id']}/artifacts", tok)["artifacts"]
    if not arts:
        print("NO_ARTIFACT"); return 3
    a = arts[0]
    os.makedirs(OUT, exist_ok=True)
    url = f"https://api.github.com/repos/{REPO}/actions/artifacts/{a['id']}/zip"
    req = urllib.request.Request(url, headers={"Authorization": "Bearer " + tok})
    opener = urllib.request.build_opener(NoRedirect)
    try:
        r = opener.open(req, timeout=60)
        loc = r.headers.get("Location")
        code = r.status
    except urllib.error.HTTPError as e:
        loc = e.headers.get("Location"); code = e.code
    print("artifact", a["name"], a["size_in_bytes"], "code", code, flush=True)
    if not loc:
        print("NO_LOCATION"); return 4
    z = os.path.join(OUT, "artifact.zip")
    subprocess.run(["aria2c", "-x8", "-s8", "-q", "--allow-overwrite=true", "-d", OUT, "-o", "artifact.zip", loc], check=False)
    print("zip", os.path.getsize(z) if os.path.exists(z) else "MISSING", flush=True)
    import zipfile
    with zipfile.ZipFile(z) as zf:
        zf.extractall(OUT)
        print("inside:", zf.namelist()[:5])
    return 0


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


if __name__ == "__main__":
    sys.exit(main())
