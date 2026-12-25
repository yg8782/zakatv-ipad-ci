import json,subprocess,base64,urllib.request,re,os
u=subprocess.run(['git','remote','get-url','origin'],capture_output=True,text=True).stdout.strip()
tok=re.search(r'https://[^@]*@',u).group(0)[8:-1]
if tok.startswith('x-access-token:'): tok=tok.split(':',1)[1]
OWNER,REPO='yg8782','zakatv-ipad-ci'
API=f'https://api.github.com/repos/{OWNER}/{REPO}'
def call(path, method='GET', body=None):
    import urllib.request
    req=urllib.request.Request(API+path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={'Authorization':f'Bearer {tok}','Accept':'application/vnd.github+json','Content-Type':'application/json','User-Agent':'zaka'})
    with urllib.request.urlopen(req,timeout=60) as r:
        return json.loads(r.read() or b'{}')
ref=call('/git/ref/heads/main')
head=ref['object']['sha']
base_tree=call(f'/git/commits/{head}')['tree']['sha']
files=[x for x in subprocess.run(['git','diff','--name-only','HEAD~1','HEAD'],capture_output=True,text=True).stdout.split('\n') if x.strip()]
print('files:',len(files))
tree_entries=[]
for f in files:
    data=open(f,'rb').read()
    blob=call('/git/blobs','POST',{'content':base64.b64encode(data).decode(),'encoding':'base64'})
    tree_entries.append({'path':f,'mode':'100644','type':'blob','sha':blob['sha']})
    print(' blob',f,len(data))
tree=call('/git/trees','POST',{'base_tree':base_tree,'tree':tree_entries})
msg=subprocess.run(['git','log','-1','--pretty=%s'],capture_output=True,text=True).stdout.strip()
commit=call('/git/commits','POST',{'message':msg,'tree':tree['sha'],'parents':[head]})
call('/git/refs/heads/main','PATCH',{'sha':commit['sha']})
print('PUSHED',commit['sha'][:12])
