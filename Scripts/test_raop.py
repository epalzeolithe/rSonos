#!/usr/bin/env python3
"""Faux émetteur AirPlay 1 pour tester rSonos sans iPhone. Nécessite openssl.

Envoie en temps réel une tonalité discrète : défi Apple-Challenge (vérifié), clé AES chiffrée RSA-OAEP,
paquets ALAC chiffrés en UDP, volume, titre, pochette, progression, puis au choix pause et changement de piste.

Usage : python3 Scripts/test_raop.py PORT [--host H] [--seconds N] [--freq HZ] [--db -24] [--pause] [--skip] [--title T]
"""
import argparse, base64, math, os, re, socket, struct, subprocess, sys, tempfile, time, zlib

p = argparse.ArgumentParser()
p.add_argument("port", type=int)
p.add_argument("--host", default="127.0.0.1")
p.add_argument("--seconds", type=float, default=8)
p.add_argument("--freq", type=float, default=440)
p.add_argument("--db", type=float, default=-24.0, help="volume AirPlay (-30…0, -144 = muet)")
p.add_argument("--amplitude", type=int, default=700)
p.add_argument("--title", default="Essai rSonos")
p.add_argument("--pause", action="store_true", help="pause de 4 s au milieu")
p.add_argument("--skip", action="store_true", help="changement de piste au milieu")
A = p.parse_args()

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
src = open(os.path.join(root, "rSonos/AirPlay1/RAOPKey.swift")).read()
b64 = re.search(r'privateKeyBase64 = "([^"]+)"', src).group(1)
tmp = tempfile.mkdtemp()
pem, pub = os.path.join(tmp, "key.pem"), os.path.join(tmp, "pub.pem")
open(pem, "w").write("-----BEGIN RSA PRIVATE KEY-----\n" + "\n".join(b64[i:i+64] for i in range(0, len(b64), 64))
                     + "\n-----END RSA PRIVATE KEY-----\n")
subprocess.run(["openssl", "rsa", "-in", pem, "-pubout", "-out", pub], check=True, capture_output=True)

def openssl(*args, data=b""):
    return subprocess.run(["openssl", *args], input=data, check=True, capture_output=True).stdout

started = time.time()
def say(text):
    print(f"[+{time.time() - started:6.2f}s] {text}", flush=True)

sock = socket.create_connection((A.host, A.port), timeout=8)
cseq = 0
def rtsp(method, headers=None, body=b""):
    global cseq
    cseq += 1
    h = {"CSeq": cseq, "User-Agent": "TestRAOP/1.0", **(headers or {})}
    if body:
        h["Content-Length"] = len(body)
    sock.sendall((f"{method} rtsp://127.0.0.1/1 RTSP/1.0\r\n" + "".join(f"{k}: {v}\r\n" for k, v in h.items()) + "\r\n").encode() + body)
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            sys.exit(f"{method} : connexion fermée")
        buf += chunk
    head, _, rest = buf.partition(b"\r\n\r\n")
    lines = head.decode().split("\r\n")
    hdrs = {l.split(":", 1)[0].lower(): l.split(":", 1)[1].strip() for l in lines[1:] if ":" in l}
    n = int(hdrs.get("content-length", 0))
    while len(rest) < n:
        rest += sock.recv(4096)
    if "200" not in lines[0]:
        sys.exit(f"{method} → {lines[0]}")
    return hdrs, rest

challenge = os.urandom(16)
h, _ = rtsp("OPTIONS", {"Apple-Challenge": base64.b64encode(challenge).decode().rstrip("=")})
resp = h["apple-response"] + "=" * (-len(h["apple-response"]) % 4)
assert openssl("pkeyutl", "-verifyrecover", "-pubin", "-inkey", pub, data=base64.b64decode(resp))[:16] == challenge
say("défi Apple-Challenge vérifié")

key, iv = os.urandom(16), os.urandom(16)
enc = openssl("pkeyutl", "-encrypt", "-pubin", "-inkey", pub, "-pkeyopt", "rsa_padding_mode:oaep", data=key)
sdp = ("v=0\r\no=iTunes 1 0 IN IP4 127.0.0.1\r\ns=iTunes\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio 0 RTP/AVP 96\r\n"
       "a=rtpmap:96 AppleLossless\r\na=fmtp:96 352 0 16 40 10 14 2 255 0 0 44100\r\n"
       f"a=rsaaeskey:{base64.b64encode(enc).decode().rstrip('=')}\r\na=aesiv:{base64.b64encode(iv).decode().rstrip('=')}\r\n").encode()
rtsp("ANNOUNCE", {"Content-Type": "application/sdp"}, sdp)

usock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); usock.bind(("0.0.0.0", 0))
csock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); csock.bind(("0.0.0.0", 0))
h, _ = rtsp("SETUP", {"Transport": f"RTP/AVP/UDP;unicast;interleaved=0-1;mode=record;control_port={csock.getsockname()[1]};timing_port=6002"})
server_port = int(re.search(r"server_port=(\d+)", h["transport"]).group(1))

_, volume_body = rtsp("GET_PARAMETER", {"Content-Type": "text/parameters"}, b"volume\r\n")
say(f"volume annoncé par le récepteur : {volume_body.decode().strip()}")
rtsp("RECORD", {"Range": "npt=0-", "RTP-Info": "seq=1;rtptime=0"})
say("RECORD accepté")
rtsp("SET_PARAMETER", {"Content-Type": "text/parameters"}, f"volume: {A.db:.6f}\r\n".encode())

def png(color):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))
    size = 300
    raw = b"".join(b"\0" + bytes(color) * size for _ in range(size))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")

def dmap(tag, val):
    return tag.encode() + struct.pack(">I", len(val)) + val

def metadata(title, color):
    items = dmap("minm", title.encode()) + dmap("asar", "Artiste d’essai".encode()) + dmap("asal", "Album d’essai".encode())
    rtsp("SET_PARAMETER", {"Content-Type": "application/x-dmap-tagged"}, dmap("mlit", items))
    rtsp("SET_PARAMETER", {"Content-Type": "image/png"}, png(color))
    rtsp("SET_PARAMETER", {"Content-Type": "text/parameters"}, f"progress: 0/0/{int(180 * 44100)}\r\n".encode())

metadata(A.title, (120, 60, 200))

class Bits:
    def __init__(s): s.v = 0; s.n = 0
    def put(s, val, bits): s.v = (s.v << bits) | (val & ((1 << bits) - 1)); s.n += bits
    def bytes(s):
        pad = -s.n % 8
        return (s.v << pad).to_bytes((s.n + pad) // 8, "big")

def alac_frame(samples):
    b = Bits(); b.put(1, 3); b.put(0, 4); b.put(0, 12); b.put(0, 1); b.put(0, 2); b.put(1, 1)
    for v in samples:
        b.put(v, 16); b.put(v, 16)
    b.put(7, 3)
    return b.bytes()

from ctypes import CDLL, c_void_p, c_size_t, c_int, create_string_buffer, byref
cc = CDLL("/usr/lib/libSystem.dylib")
def encrypt(data):
    n = len(data) & ~15
    if not n:
        return data
    out, moved = create_string_buffer(n), c_size_t(0)
    cc.CCCrypt(0, 0, 0, key, c_size_t(16), iv, data, c_size_t(n), out, c_size_t(n), byref(moved))
    return out.raw[:n] + data[n:]

seq, ts, sample = 1, 0, 0
def stream(seconds, freq):
    global seq, ts, sample
    begin = time.time()
    count = int(seconds * 44100 / 352)
    for i in range(count):
        samples = [int(A.amplitude * math.sin(2 * math.pi * freq * (sample + k) / 44100)) for k in range(352)]
        pkt = struct.pack(">BBHII", 0x80, 0xE0 if i == 0 else 0x60, seq & 0xFFFF, ts, 0x1234ABCD) + encrypt(alac_frame(samples))
        usock.sendto(pkt, (A.host, server_port))
        seq += 1; ts += 352; sample += 352
        time.sleep(max(0, begin + (i + 1) * 352 / 44100 - time.time()))

say(f"envoi audio ({A.freq:.0f} Hz)")
if A.pause or A.skip:
    stream(A.seconds / 2, A.freq)
    rtsp("FLUSH", {"RTP-Info": f"seq={seq};rtptime={ts}"})
    if A.pause:
        say("pause (FLUSH)")
        time.sleep(4)
        say("reprise")
    else:
        say("changement de piste")
        metadata(A.title + " — piste 2", (200, 90, 60))
    stream(A.seconds / 2, A.freq * 1.5)
else:
    stream(A.seconds, A.freq)
rtsp("TEARDOWN")
say("TEARDOWN : fin")
