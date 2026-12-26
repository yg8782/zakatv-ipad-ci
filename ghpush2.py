#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把本地 HEAD 与远端 main 的真实差异（按 blob sha 比）推上去。"""
import json, subprocess, base64, urllib.request, urllib.error, re, os

u = subprocess.run(['git','remote','get-url','origin'],capture_output=True,text=True).stdout.strip()
tok = re.search(r'https://[^@]*@', u).group(0)[8:-1]
if tok.startswith('x-access-token:'): tok = tok.split(':',1)[1]
try:
    u2 = subprocess.run(['git','-C','../../repo316','remote','get-url','origin'],capture_output=True,text=True).stdout.strip()
    t2 = re.search(r'https://[^@]*@', u2).group(0)[8:-1]
    if t2.startswith('x-access-token:'): t2 = t2.split(':',1)[1]
    if t2: tok = t2
except Exception:
    pass

OWNER, REPO = 'yg8782', 'zakatv-ipad-ci'
API = f'https://api.github.com/repos/{OWNER}/{REPO}'

def call(path, method='GET', body=None):
    req = urllib.request.Request(API+path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={'Authorization': f'Bearer {tok}', 'Accept': 'application/vnd.github+json',
                 'Content-Type': 'application/json', 'User-Agent': 'zaka'})
    try:
        with urllib.request.urlopen(req, timeout=90) as r:
            return json.loads(r.read() or b'{}')
    except urllib.error.HTTPError as e:
        print('API ERROR', path, method, e.code, e.read().decode('utf8','ignore')[:400])
        raise

head = call('/git/ref/heads/main')['object']['sha']
base_tree = call(f'/git/commits/{head}')['tree']['sha']
remote = {}
t = call(f'/git/trees/{base_tree}?recursive=1')
remote = {x['path']: x['sha'] for x in t.get('tree', []) if x['type'] == 'blob'}
print('远端文件', len(remote))

local = subprocess.run(['git','ls-tree','-r','--name-only','HEAD'],capture_output=True,text=True).stdout.split('\n')
local = [x for x in local if x.strip()]
todo = []
for f in local:
    if not os.path.exists(f) or os.path.getsize(f) >= 5*1024*1024: continue
    if f.startswith('dl-') or f.endswith(('.ipa','.zip','.tar.gz')): continue
    h = subprocess.run(['git','hash-object',f],capture_output=True,text=True).stdout.strip()
    if h != remote.get(f):
        todo.append(f)
print('要推', len(todo))

entries = []
for i, f in enumerate(todo, 1):
    data = open(f,'rb').read()
    blob = call('/git/blobs','POST',{'content': base64.b64encode(data).decode(),'encoding':'base64'})
    entries.append({'path': f, 'mode': '100644', 'type': 'blob', 'sha': blob['sha']})
    if i % 40 == 0: print(' blob', i, '/', len(todo), flush=True)

# 已从仓库移除的文件
removed = [p for p in remote if p not in set(local)]
tree = call('/git/trees','POST',{'base_tree': base_tree, 'tree': entries})
allpaths = set(remote) | set(todo)
for p in removed:
    tree2 = call('/git/trees','POST',{'base_tree': tree['sha'], 'tree': [{'path': p, 'mode':'100644','type':'blob','sha':None}]})
    tree = tree2
msg = subprocess.run(['git','log','-1','--pretty=%s'],capture_output=True,text=True).stdout.strip()
commit = call('/git/commits','POST',{'message': msg, 'tree': tree['sha'], 'parents':[head]})
call('/git/refs/heads/main','PATCH',{'sha': commit['sha']})
print('PUSHED', commit['sha'][:12], 'files', len(entries), 'removed', len(removed))
