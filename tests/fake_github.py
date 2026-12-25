"""A pretend GitHub: X/latest leads to X/tag/<version>, like the real release link."""
import functools, http.server, os, sys
class H(http.server.SimpleHTTPRequestHandler):
    def send_head(self):
        if self.path.endswith('/latest'):
            tag = open(self.translate_path(self.path)).read().strip()
            self.send_response(302); self.send_header('Location', os.path.dirname(self.path) + '/tag/' + tag); self.send_header('Content-Length', '0'); self.end_headers()
            return None
        return super().send_head()
http.server.ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), functools.partial(H, directory=sys.argv[2])).serve_forever()
