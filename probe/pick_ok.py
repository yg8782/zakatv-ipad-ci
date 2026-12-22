import json,os
p='probe/urls_miss.txt.result.json'
if os.path.exists(p):
    r=json.load(open(p))
    ok=[x for x in r if x.get('ok')]
    print('OKCOUNT',len(ok),'of',len(r))
    open('probe/ok_miss.txt','w').write('\n'.join(x['url'] for x in ok)+'\n')
else:
    open('probe/ok_miss.txt','w').write('')
