#!/usr/bin/env python3
"""TCP traceroute (no traceroute package needed). Run with sudo.
Usage: tcp-traceroute.py <dst> <port> [max_hops] [timeout_s]
Sends TCP SYNs with increasing TTL and listens for ICMP time-exceeded.
"""
import errno, select, socket, sys, time

dst = sys.argv[1]
port = int(sys.argv[2])
max_hops = int(sys.argv[3]) if len(sys.argv) > 3 else 8
timeout = float(sys.argv[4]) if len(sys.argv) > 4 else 1.5

icmp = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_ICMP)
dst_packed = socket.inet_aton(dst)

for ttl in range(1, max_hops + 1):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.IPPROTO_IP, socket.IP_TTL, ttl)
    s.setblocking(False)
    start = time.time()
    s.connect_ex((dst, port))
    result = None
    while time.time() - start < timeout and result is None:
        r, w, _ = select.select([icmp], [s], [], 0.1)
        if icmp in r:
            data, addr = icmp.recvfrom(2048)
            ihl = (data[0] & 0x0F) * 4
            typ = data[ihl]
            inner = data[ihl + 8:]           # original IP header of our probe
            if typ in (3, 11) and len(inner) >= 20 and inner[16:20] == dst_packed:
                result = ("%s%s" % (addr[0], " (unreachable)" if typ == 3 else ""),
                          "hop")
        if w:
            err = s.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR)
            if err == 0:
                result = (dst, "OPEN")
            elif err == errno.ECONNREFUSED:
                result = (dst, "REFUSED (host reached, port closed)")
    s.close()
    ms = round((time.time() - start) * 1000)
    if result:
        extra = "" if result[1] == "hop" else "  <-- " + result[1]
        print("%2d  %-28s %4d ms%s" % (ttl, result[0], ms, extra), flush=True)
        if result[1] != "hop":
            break
    else:
        print("%2d  *" % ttl, flush=True)
