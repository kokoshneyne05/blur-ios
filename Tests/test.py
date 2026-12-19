import ctypes as c
import gzip
import http.client
import os
import shutil
import socket
import subprocess
import tempfile
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

here = Path(__file__).resolve().parent
key = "0123456789abcdef" * 2
tmp = tempfile.TemporaryDirectory()
root = Path(tmp.name) / "game"
shutil.copytree(here / "Fixture", root)
lib = root.parent / "server.so"
flags = ["-dynamiclib"] if sys.platform=="darwin" else ["-shared","-fPIC","-pthread"]
subprocess.run([os.environ.get("CC", "cc"), "-Wall", "-Wextra", "-Werror", "-O2",
                *flags, here.parent/"BLUR/Server.c", "-o", lib], check=True)
s = c.CDLL(str(lib), use_errno=True)
s.blur_start.restype = c.c_void_p
s.blur_start.argtypes = [c.c_char_p, c.c_ushort, c.c_char_p, c.c_void_p]
s.blur_start_online.restype = c.c_void_p
s.blur_start_online.argtypes = [c.c_char_p, c.c_ushort, c.c_char_p, c.c_char_p, c.c_void_p]
s.blur_port.restype = c.c_ushort
s.blur_stop.argtypes = s.blur_port.argtypes = s.blur_ready.argtypes = [c.c_void_p]
s.blur_ready.restype = s.blur_valid_html.restype = c.c_bool
s.blur_valid_html.argtypes = [c.c_char_p, c.c_char_p]
def start(port=0):
    return s.blur_start(bytes(root), port, key.encode(), None)
server = start()
assert server and s.blur_ready(server), c.get_errno()
port = s.blur_port(server)
assert port and not start(port)
print("Listening, port collision handled", flush=True)

def get(path, status=200, method="GET", **headers):
    h = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    headers.setdefault("Cookie", "a=1; blur_session="+key+"; b=2")
    h.request(method, "/"+path, headers=headers)
    r = h.getresponse()
    assert r.status == status, (path, r.status, status)
    data = r.read()
    h.close()
    return data, r.headers

try:
    (root.parent/"secret").write_text("private")
    (root/"link").symlink_to(root.parent/"secret")
    (root/"dir").symlink_to(root.parent, target_is_directory=True)
    (root/"bad.html").write_bytes(b"\0"*100)
    assert s.blur_valid_html(bytes(root), b"index.html")
    for name in ("bad.html", "../secret", "link", "dir/secret"):
        assert not s.blur_valid_html(bytes(root), name.encode())
    for name in ("link","dir/secret","../secret","%2e%2e/secret","miss","/etc/passwd"):
        get(name,404)
    for name in ("a%00", "a%", "..%2fsecret","a%5cb"):
        get(name,400)
    get("",403,Cookie="")
    get("",403,Host="example.org")
    get("",405,method="POST")
    page, h = get("index.html?query")
    assert page == get("")[0] and h["Content-Type"] == "text/html"
    offline = "connect-src 'self' blob: data:;"
    assert offline in h["Content-Security-Policy"]
    _, cached = get("",304,**{"If-None-Match":h["ETag"]})
    assert offline in cached["Content-Security-Policy"]
    endpoint = b"wss://races.example.org:8443"
    for bad in [b"ws://races.example.org", b"wss://*.example.org", b"wss://foo/any",
                b"wss://foo:65536", b"wss://-foo", b"wss://foo; default-src *",
                b"wss://foo\r\nPwn: true", b"wss://foo bar", b"wss://foo@bar"]:
        assert not s.blur_start_online(bytes(root), 0, key.encode(), bad, None), bad
    another = s.blur_start_online(bytes(root), 0, key.encode(), endpoint, None)
    assert another
    oldport = port
    try:
        port = s.blur_port(another)
        _, online = get("index.html")
        _, online_cached = get("index.html",304,**{"If-None-Match":online["ETag"]})
        for headers in [online, online_cached]:
            assert "connect-src 'self' blob: data: wss://races.example.org:8443;" in headers["Content-Security-Policy"]
        assert "'*" not in online["Content-Security-Policy"]
    finally:
        s.blur_stop(another)
        port = oldport
    print("Offline CSP preserved; online permits one exact encrypted origin", flush=True)
    for ext, mime in {"mjs":"text/javascript","wasm":"application/wasm","css":"text/css",
                      "mp4":"video/mp4","woff2":"font/woff2","pak":"application/octet-stream"}.items():
        (root/("test."+ext)).write_bytes(b"test")
        assert get("test."+ext)[1]["Content-Type"] == mime
    for ext, encoding in (("js.gz","gzip"),("wasm.br","br")):
        (root/("test."+ext)).write_bytes(gzip.compress(b"test") if encoding=="gzip" else bytes.fromhex("8b03800061736d0100000003"))
        assert get("test."+ext)[1]["Content-Encoding"] == encoding
    size = 6*1024**3+123
    with (root/"big.bin").open("wb") as f:
        f.seek(size-4)
        f.write(b"TAIL")
    data, h = get("big.bin",method="HEAD")
    assert not data and int(h["Content-Length"]) == size
    for arg in ("-4",f"{size-4}-",f"{size-4}-{size+1}"):
        data,h=get("big.bin",206,Range="bytes="+arg)
        assert data==b"TAIL" and h["Content-Range"]==f"bytes {size-4}-{size-1}/{size}"
    get("big.bin",416,Range=f"bytes={size}-")
    get("big.bin",416,Range="bytes=-0")
    def stream(i):
        data, _ = get("big.bin",206,Range=f"bytes={size-1048576}-")
        assert len(data)==1048576 and data[-4:]==b"TAIL"
    with ThreadPoolExecutor(8) as pool:
        list(pool.map(stream, range(64)))
    print("HTTP, isolation, cache, MIME, compression headers, parallel 64 MiB from 6 GiB sparse file passed",flush=True)
    if os.getenv("BROWSER"):
        from playwright.sync_api import sync_playwright
        with sync_playwright() as pw:
            if os.environ["BROWSER"] == "webkit":
                browser = pw.webkit.launch()
            else:
                browser = pw.chromium.launch(executable_path=os.environ["BROWSER"])
            print("Testing", browser.version,flush=True)
            ctx = browser.new_context()
            url = f"http://127.0.0.1:{port}/"
            ctx.add_cookies([dict(name="blur_session",value=key,url=url,httpOnly=True)])
            for count in (1,2):
                p=ctx.new_page()
                p.on("pageerror", lambda e: print(e))
                p.on("console", lambda m: print(m.text) if m.type=="error" else None)
                p.goto(url)
                p.wait_for_function("document.querySelector('output').textContent.startsWith('OK')",timeout=6000)
                assert p.locator("output").inner_text()==f"OK {count}"
                assert p.evaluate("document.cookie")==""
                assert p.evaluate("async () => (await fetch('/test.js.gz')).text()") == "test"
                assert p.evaluate("async () => !!(await WebAssembly.instantiateStreaming(fetch('/test.wasm.br'))).instance")
                assert p.evaluate("""() => new Promise(resolve => {
                    let xhr = new XMLHttpRequest()
                    xhr.open('GET','/assets/test.css')
                    xhr.onload = () => resolve(xhr.status===200 && xhr.responseText.includes('--loaded'))
                    xhr.onerror = () => resolve(false)
                    xhr.send()
                })""")
                p.close()
            browser.close()
            print("Browser fixture, storage, worker passed")
finally:
    s.blur_stop(server)
server = start(port)
assert server
conn = socket.create_connection(("127.0.0.1",port))
conn.sendall(b"GET /")
s.blur_stop(server)
conn.close()
print("Restart on same port and shutdown passed")


# Managed downloaded layers override only their listed paths. No change to cookie,
# origin/port continuity or the base directory; absent files fall back to base.
s.blur_start_overlay.restype = c.c_void_p
s.blur_start_overlay.argtypes = [c.c_char_p, c.c_char_p, c.c_ushort, c.c_char_p, c.c_char_p, c.c_void_p]
overlay = root.parent / "overrides"
(overlay / "assets").mkdir(parents=True)
(overlay / "assets/test.css").write_text("/* verified overlay CSS */", encoding="utf-8")
(overlay / "assets/new-version.js").write_text("export const version = 2;", encoding="utf-8")
os.symlink(root/"index.html", overlay/"never-follow.html")
token = b"1234567890ABCDEF1234567890ABCDEF"
endpoint = b"wss://blur.abdm.dpdns.org"
old_port = port
server = s.blur_start_overlay(os.fsencode(root), os.fsencode(overlay), old_port, token, endpoint, None)
assert server and s.blur_port(server) == old_port
def get_layer(path, headers={}):
    conn = http.client.HTTPConnection("127.0.0.1", old_port, timeout=3)
    try:
        conn.request("GET", path, headers=headers)
        response = conn.getresponse()
        return response.status, response.read(), dict(response.getheaders())
    finally:
        conn.close()
try:
    cookie = {"Cookie":"blur_session="+token.decode()}
    assert get_layer("/assets/test.css")[0] == 403
    status, data, headers = get_layer("/assets/test.css",cookie)
    assert status == 200 and data == b"/* verified overlay CSS */" and "text/css" in headers["Content-Type"]
    assert endpoint.decode() in headers["Content-Security-Policy"]
    assert get_layer("/assets/new-version.js",cookie)[1] == b"export const version = 2;"
    assert get_layer("/index.html",cookie)[1] == (root/"index.html").read_bytes()
    assert get_layer("/never-follow.html",cookie)[0] == 404
    assert get_layer("/%2e%2e/overrides/assets/test.css",cookie)[0] == 404
    assert get_layer("/assets/test.css",dict(cookie, **{"If-None-Match":headers["ETag"]}))[0] == 304
    assert get_layer("/assets/test.css",dict(cookie, Range="bytes=0-4"))[:2] == (206,data[:5])
finally:
    s.blur_stop(server)
assert b"verified overlay CSS" not in (root/"assets/test.css").read_bytes()
print("Versioned overlay shadow, fallback, no base writes, cookie policy and stable port passed")
