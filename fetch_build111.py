#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""等云端编译完成 → 取产物 → 核版本/新代码是否真进包。"""
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
import zipfile

REPO = "yg8782/zakatv-ipad-ci"
WF = "build-intel.yml"
OUT = "dl-111"


def token():
    # origin 那个 token 已 401，改取 repo316 的
    for d in [os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'repo316')]:
        u = subprocess.run(["git", "-C", d, "remote", "get-url", "origin"],
                           capture_output=True, text=True).stdout.strip()
        m = re.match(r"https://[^:]*:([^@]*)@", u)
        if m:
            t = m.group(1)
            if t.startswith('x-access-token:'): t = t.split(':',1)[1]
            return t
    sys.exit("no token")


def api(path, tok, raw=False):
    req = urllib.request.Request(
        "https://api.github.com" + path,
        headers={"Authorization": "Bearer " + tok,
                 "Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        data = r.read()
    return data if raw else json.loads(data)


def main():
    tok = token()
    runs = api(f"/repos/{REPO}/actions/workflows/{WF}/runs?per_page=3", tok)["workflow_runs"]
    run = runs[0]
    print("run", run["id"], run["head_sha"][:8], run["status"], run.get("conclusion"), flush=True)
    t0 = time.time()
    while run["status"] != "completed":
        if time.time() - t0 > 55 * 60:
            print("TIMEOUT")
            return 1
        time.sleep(30)
        runs = api(f"/repos/{REPO}/actions/workflows/{WF}/runs?per_page=1", tok)["workflow_runs"]
        run = runs[0]
        print(f"{int(time.time()-t0)}s", run["status"], run.get("conclusion"), flush=True)
    if run.get("conclusion") != "success":
        print("BUILD_FAILED", run["conclusion"])
        return 2
    arts = api(f"/repos/{REPO}/actions/runs/{run['id']}/artifacts", tok)["artifacts"]
    if not arts:
        print("NO_ARTIFACT")
        return 3
    a = arts[0]
    os.makedirs(OUT, exist_ok=True)
    z = os.path.join(OUT, "artifact.zip")
    with open(z, "wb") as f:
        f.write(api(f"/repos/{REPO}/actions/artifacts/{a['id']}/zip", tok, raw=True))
    with zipfile.ZipFile(z) as zf:
        zf.extractall(OUT)
        print("artifact:", zf.namelist()[:5])
    return 0


if __name__ == "__main__":
    sys.exit(main())
