import ctypes, os, sys, struct, time
libc = ctypes.CDLL(None, use_errno=True)
pid = int(sys.argv[1]); dur=float(sys.argv[2]); fds = [int(x) for x in sys.argv[3:]]
pfd = libc.syscall(434, pid, 0)
lfs=[libc.syscall(438, pfd, fd, 0) for fd in fds]
t=time.time()
while time.time()-t<dur:
    for lf in lfs: os.write(lf, struct.pack("Q", 1))
    time.sleep(0.05)
