"""Offline test. The isolated core has synthetic proxies and no default route to the internet."""
import concurrent.futures
import json
import pathlib
import socket
import subprocess
import tempfile
import threading
import time
import sys

BASE = pathlib.Path(__file__).resolve().parent.parent
CORE = '/Applications/Clash Verge.app/Contents/MacOS/verge-mihomo'
DUMMY = {'key':'a'*32, 'multiplier':997}
BIND = '127.0.0.1'
step = 'boot'

def take(conn,n):
    out=b''
    while len(out)<n:
        buf=conn.recv(n-len(out))
        if not buf: raise ValueError()
        out+=buf
    return out

def fixture(listener, label):
    try:
        con,_=listener.accept()
        with con:
            con.settimeout(6)
            hello=take(con,2)
            assert hello[0]==5
            take(con,hello[1])
            con.sendall(b'\x05\x00')
            req=take(con,4)
            assert req[:3]==b'\x05\x01\x00'
            n={1:4,4:16}.get(req[-1])
            if n is None:n=take(con,1)[0]
            take(con,n+2)
            con.sendall(b'\x05\x00\x00\x01'+b'\x00'*6)
            assert take(con,4)==b'ping'
            con.sendall(label)
    except Exception:pass

def client(l,expected,invalid=False):
    with socket.create_connection((BIND,l['port']),timeout=4) as s:
        s.sendall(b'\x05\x01\x02')
        assert take(s,2)==b'\x05\x02'
        user=l['users'][0]['username'].encode()
        pwd=(DUMMY['key'] if not invalid else 'invalid').encode()
        s.sendall(b'\x01'+bytes([len(user)])+user+bytes([len(pwd)])+pwd)
        auth=take(s,2)
        if invalid:
            assert auth[1]!=0
            return
        assert auth==b'\x01\x00'
        s.sendall(b'\x05\x01\x00\x01\xc0\x00\x02\x01\x01\xbb')
        result=take(s,4)
        assert result[1]==0
        n={1:4,4:16}.get(result[-1])
        if n is None:n=take(s,1)[0]
        take(s,n+2)
        s.sendall(b'ping')
        assert take(s,len(expected))==expected

def run():
    global step
    step='local.servers'
    listeners=[]
    proxies=[]
    values=[b'alpha',b'bravo']
    for i,title in enumerate(['🌍 测试节点 A | 流量', '合成代理 B']):
        listener=socket.socket()
        listener.bind((BIND,0))
        listener.listen()
        listener.settimeout(14)
        listeners.append(listener)
        threading.Thread(target=fixture,args=(listener,values[i]),daemon=True).start()
        proxies.append(dict(name=title,type='socks5',server=BIND,port=listener.getsockname()[1]))
    step='script'
    js=(BASE/'Integration/Clash.js').read_text().replace('__SETTINGS__',json.dumps(DUMMY))
    raw={'proxies':proxies,'rules':['MATCH,REJECT'],'log-level':'silent','mode':'rule','allow-lan':False}
    code=js+'\nprocess.stdout.write(JSON.stringify(multiBrowserRoutes('+json.dumps(raw)+')));'
    data=subprocess.check_output(['node','-e',code],stderr=subprocess.DEVNULL)
    settings=json.loads(data)
    assert settings['rules']==raw['rules'] and len(settings['listeners'])==2
    slots=settings['listeners']
    for s in slots:assert s['listen']==BIND and not s['udp']
    with tempfile.TemporaryDirectory(dir=BASE/'work') as tmp:
        conf=pathlib.Path(tmp)/'config.yaml'
        conf.write_bytes(data)
        step='core'
        proc=subprocess.Popen([CORE,'-d',tmp,'-f',str(conf)],stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        try:
            for _ in range(65):
                if proc.poll() is not None:raise ValueError()
                try:
                    with socket.create_connection((BIND,slots[0]['port']),timeout=0.2):break
                except OSError:time.sleep(.1)
            else:raise TimeoutError()
            step='credentials'
            client(slots[0],values[0],True)
            step='route'
            with concurrent.futures.ThreadPoolExecutor(2) as pool:
                checks=[pool.submit(client,s,v) for s,v in zip(slots,values)]
                for task in checks:task.result()
            print('PASS isolated.mihomo two.routes local.auth wrong.password no.direct')
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:proc.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
    for listener in listeners:listener.close()
try:run()
except Exception as e:
    print('FAIL smoke',step,type(e).__name__)
    sys.exit(1)

