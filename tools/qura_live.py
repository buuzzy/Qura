import json, os, signal, subprocess, sys, time, datetime
ROOT=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN=os.path.join(ROOT, 'build', 'Qura.app', 'Contents', 'MacOS', 'Qura')
LOG=os.path.expanduser('~/Library/Logs/Qura/trace.jsonl')
CMDS=[c.strip() for c in ' '.join(sys.argv[1:]).split('||') if c.strip()]
WAIT=float(os.environ.get('WAIT_STEP','300'))
subprocess.run(['pkill','-x','Qura']); time.sleep(0.8)
open(LOG,'w').close()
env=dict(os.environ, QURA_AUTOMATION='1', QURA_TRACE='1')
out=open('/tmp/qura_op.out','w'); err=open('/tmp/qura_op.err','w')
app=subprocess.Popen([BIN], env=env, stdin=subprocess.PIPE, stdout=out, stderr=err, text=True)
pos=0; online=False
def read_new():
    global pos
    try:
        with open(LOG,'rb') as f:
            f.seek(pos); data=f.read()
    except Exception:
        return []
    cut=data.rfind(b'\n')
    if cut < 0: return []
    chunk=data[:cut+1]; pos += len(chunk)
    out=[]
    for l in chunk.splitlines():
        try: out.append(json.loads(l))
        except Exception: continue
    return out
def fmt(ts): return datetime.datetime.fromtimestamp(ts).strftime('%H:%M:%S.%f')[:-3]
t0=time.time()
while time.time()-t0 < 30:
    for d in read_new():
        e=d.get('event') or d.get('type'); t=fmt(d['ts']) if d.get('ts') else ''
        if e=='model.in' and d.get('keys')=='toolCall':
            print(t,'TOOLCALL',d.get('calls'),json.dumps(d.get('args'),ensure_ascii=False)[:180],flush=True)
        elif e in ('op.request','op.result','think.request','think.result','think.done','op.nudge','op.nudge_limit','task.done','notice','session.online','session.halt','fault','error'):
            print(t,e,json.dumps({k:v for k,v in d.items() if k not in ('ts','event','digest')},ensure_ascii=False)[:220],flush=True)
        if e=='session.online': online=True
    if online: break
    time.sleep(0.2)
results=[]
if not online: print('NO ONLINE',flush=True)
for cmd in CMDS:
    print('>>> SAY',cmd,flush=True)
    app.stdin.write('say '+cmd+'\n'); app.stdin.flush()
    t1=time.time(); got=None
    while time.time()-t1 < WAIT:
        for d in read_new():
            e=d.get('event') or d.get('type'); t=fmt(d['ts'])
            if e=='model.in' and d.get('keys')=='toolCall':
                print(t,'TOOLCALL',d.get('calls'),json.dumps(d.get('args'),ensure_ascii=False)[:180],flush=True)
            elif e in ('op.request','op.result','think.request','think.result','think.done','op.nudge','op.nudge_limit','task.done','notice','session.halt','fault','op_cancel'):
                print(t,e,json.dumps({k:v for k,v in d.items() if k not in ('ts','event','digest')},ensure_ascii=False)[:220],flush=True)
            if e=='task.done':
                got=(d.get('status'),d.get('summary'))
        if got: break
        time.sleep(0.15)
    results.append(got if got else ('timeout','模型未结束当前任务'))
    print('>>> RESULT',results[-1],'elapsed %.1fs'%(time.time()-t1),flush=True)
    if got is None: break
    time.sleep(1.5)
print('=== RESULTS',results,flush=True)
try:
    app.stdin.write('quit\n'); app.stdin.flush()
except Exception: pass
time.sleep(0.6)
if app.poll() is None: app.terminate()
try: app.wait(timeout=3)
except Exception: app.kill()
subprocess.run(['screencapture','-x','/tmp/qura_screen.png'])
print('done',flush=True)
