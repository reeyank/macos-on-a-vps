import json, socket, sys
def qmp(sock, *cmds):
    s = socket.socket(socket.AF_UNIX); s.connect(sock); f = s.makefile('rw')
    f.readline(); f.write(json.dumps({"execute":"qmp_capabilities"})+"\n"); f.flush(); f.readline()
    out=[]
    for c in cmds:
        f.write(json.dumps(c)+"\n"); f.flush()
        while True:
            r=json.loads(f.readline())
            if 'return' in r or 'error' in r: out.append(r); break
    s.close(); return out
if __name__=='__main__':
    sock=sys.argv[1]; cmd=json.loads(sys.argv[2]); print(json.dumps(qmp(sock,cmd)))
