"""Fake DLNA TV: rejects the first format it is offered, probes with HEAD, then records the stream."""
import http.server, re, socketserver, sys, threading, urllib.request, html
out, port = sys.argv[1], int(sys.argv[2])
uri, tries, halt = None, 0, threading.Event()
DESC = '''<?xml version="1.0"?><root xmlns="urn:schemas-upnp-org:device-1-0"><device><friendlyName>Fake BRAVIA &amp; Co</friendlyName><modelName>KD-TEST</modelName><serviceList>
<service><serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType><controlURL>/cm</controlURL></service>
<service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/av</controlURL></service></serviceList></device></root>'''
def play():
    urllib.request.urlopen(urllib.request.Request(uri, method='HEAD')).close()
    r = urllib.request.urlopen(uri); print('TV headers', dict(r.headers), flush=True)
    with open(out, 'wb') as f:
        while not halt.is_set():
            d = r.read(65536)
            if not d: break
            f.write(d)
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body):
        self.send_response(code); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body.encode())
    def do_GET(self): self.send(200, DESC)
    def do_POST(self):
        global uri, tries
        body = self.rfile.read(int(self.headers['Content-Length'])).decode()
        act = self.headers['SOAPACTION'].strip('"').split('#')[1]; print('TV', act, flush=True)
        if act == 'GetProtocolInfo':
            return self.send(200, '<Sink>http-get:*:image/jpeg:*,http-get:*:video/mpeg:DLNA.ORG_PN=AVC_TS_HD_60_AC3_ISO;DLNA.ORG_OP=01,http-get:*:video/mpeg:*</Sink>')
        if act == 'SetAVTransportURI':
            tries += 1
            didl = html.unescape(re.search('<CurrentURIMetaData>(.*?)</CurrentURIMetaData>', body, re.S)[1])
            import xml.dom.minidom; xml.dom.minidom.parseString(didl)
            print('TV offered', re.search('protocolInfo="(.*?)"', didl)[1], flush=True)
            if tries == 1: return self.send(500, '<errorDescription>Illegal MIME-type</errorDescription>')
            uri = re.search('<CurrentURI>(.*?)</', body)[1]
        if act == 'Play': threading.Thread(target=play, daemon=True).start()
        if act == 'Stop' and uri: halt.set()
        self.send(200, '<ok/>')
socketserver.ThreadingTCPServer.allow_reuse_address = True
socketserver.ThreadingTCPServer(('127.0.0.1', port), H).serve_forever()
