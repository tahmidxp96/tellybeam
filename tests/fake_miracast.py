"""Fake Miracast-over-Infrastructure receiver: checks the handshake, records the RTP payload."""
import socket, sys, threading, time, re
out = sys.argv[1]
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('127.0.0.1', 7250)); s.listen(1)
c, _ = s.accept(); m = c.recv(4096)
assert int.from_bytes(m[:2], 'big') == len(m) and m[2:4] == b'\1\1', m
i, t = 4, {}
while i < len(m): n = int.from_bytes(m[i+1:i+3], 'big'); t[m[i]] = m[i+3:i+3+n]; i += 3 + n
port = int.from_bytes(t[2], 'big'); print('SINK source ready:', t[0].decode('utf-16le') != '', port, len(t[3]), flush=True)
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4000000); u.bind(('127.0.0.1', 0)); rp = u.getsockname()[1]
stat = dict(n=0, lost=0, last=None)
def rtp():
    with open(out, 'wb') as f:
        while True:
            d = u.recv(2048); q = int.from_bytes(d[2:4], 'big'); assert d[:2] == b'\x80\x21' and (len(d) - 12) % 188 == 0
            if stat['last'] is not None: stat['lost'] += (q - stat['last'] - 1) & 0xffff
            stat['last'] = q; stat['n'] += 1; f.write(d[12:]); f.flush()
threading.Thread(target=rtp, daemon=True).start()
r = socket.create_connection(('127.0.0.1', port)); f = r.makefile('rwb'); cs = 100
def read():
    h = []
    while (l := f.readline().decode()) not in ('\r\n', ''): h.append(l.strip())
    if not h: sys.exit(print('SINK closed', stat, flush=True))
    n = next((int(x.split(':')[1]) for x in h if x.lower().startswith('content-length')), 0)
    return h, f.read(n).decode()
def w(x): f.write(x.encode()); f.flush()
def req(m, u, *h):
    global cs; cs += 1; w('\r\n'.join([f'{m} {u} RTSP/1.0', f'CSeq: {cs}', *h]) + '\r\n\r\n')
asked = False
while True:
    h, b = read(); print('SINK <', h[0], b.replace('\r\n', ' | '), flush=True)
    if h[0].startswith('RTSP'):
        tr = [x for x in h if x.startswith('Transport')]; 
        if tr: req('PLAY', url, 'Session: 1')
        continue
    seq = next(x for x in h if x.startswith('CSeq'))
    if h[0].startswith('GET_PARAMETER') and 'wfd_video' in b:
        body = f'wfd_video_formats: 00 00 03 10 0001FFFF 1FFFFFFF 00000FFF 00 0000 0000 00 none none\r\nwfd_audio_codecs: LPCM 00000003 00, AAC 00000001 00\r\nwfd_client_rtp_ports: RTP/AVP/UDP;unicast {rp} 0 mode=play\r\n'
        w(f'RTSP/1.0 200 OK\r\n{seq}\r\nContent-Type: text/parameters\r\nContent-Length: {len(body)}\r\n\r\n{body}')
    else: w(f'RTSP/1.0 200 OK\r\n{seq}\r\nPublic: org.wfa.wfd1.0, GET_PARAMETER, SET_PARAMETER\r\n\r\n')
    if h[0].startswith('OPTIONS'): req('OPTIONS', '*', 'Require: org.wfa.wfd1.0')
    if 'presentation_URL' in b: url = re.search(r'URL: (\S+)', b)[1]
    if 'trigger_method: SETUP' in b: req('SETUP', url, f'Transport: RTP/AVP/UDP;unicast;client_port={rp}')
    if 'TEARDOWN' in b: print('SINK stop message', c.recv(4096)[2:4], flush=True)
