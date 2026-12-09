"""One-run RFC 3161 responder. Its test CA is trusted only on this disposable VM."""
import http.server
import os
import pathlib
import subprocess
import sys

openssl, work = sys.argv[1:3]
artifacts = [os.path.abspath(f) for f in sys.argv[3:]]
os.chdir(work)
def run(*args):
    subprocess.run([openssl, *args], check=True, stdout=subprocess.DEVNULL)

if not artifacts:
    run("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "3",
        "-subj", "/CN=QingClaw Installer QA Timestamp Root", "-keyout", "root.key", "-out", "root.pem",
        "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign,cRLSign")
    run("x509","-in","root.pem","-outform","der","-out","root.cer")
    run("req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=QingClaw Installer QA Timestamp",
        "-keyout", "tsa.key", "-out", "tsa.csr")
    pathlib.Path("extensions.cnf").write_text("basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,timeStamping\n")
    run("x509", "-req", "-in", "tsa.csr", "-CA", "root.pem", "-CAkey", "root.key", "-CAcreateserial",
        "-days", "2", "-sha256", "-extfile", "extensions.cnf", "-out", "tsa.pem")
    pathlib.Path("serial").write_text("01\n")
    pathlib.Path("ts.cnf").write_text("""[tsa]
    default_tsa = responder
    [responder]
    serial=serial
    signer_cert=tsa.pem
    signer_key=tsa.key
    certs=root.pem
    signer_digest=sha256
    default_policy=1.3.6.1.4.1.55555.1
    digests=sha256,sha384,sha512
    ess_cert_id_chain=no
    ess_cert_id_alg=sha256
    """)
class Timestamp(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        req = self.rfile.read(int(self.headers["Content-Length"]))
        pathlib.Path("current.tsq").write_bytes(req)
        res = subprocess.run([openssl, "ts", "-reply", "-config", "ts.cnf", "-queryfile", "current.tsq"], stdout=subprocess.PIPE, check=True).stdout
        self.send_response(200)
        self.send_header("Content-Type", "application/timestamp-reply")
        self.send_header("Content-Length", str(len(res)))
        self.end_headers()
        self.wfile.write(res)
server=http.server.HTTPServer(("127.0.0.1", 0), Timestamp)
if artifacts:
    import threading
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    for start in range(0,len(artifacts),100):
        subprocess.run([os.environ["QA_SIGNTOOL"], "sign", "/fd", "SHA256", "/sha1",
                        os.environ["QA_THUMB"], "/tr", "http://127.0.0.1:" + str(server.server_port),
                        "/td", "SHA256", *artifacts[start:start+100]], check=True)
    server.shutdown()
else:
    pathlib.Path("port").write_text(str(server.server_port))
    server.serve_forever()
