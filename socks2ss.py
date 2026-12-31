#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""本地 SOCKS5 → Shadowsocks 转换器，只为实测节点用。
起来之后 curl --socks5-hostname 127.0.0.1:PORT <url> 就是走那个节点。
"""
import socket, threading, struct, os, hashlib, hmac, sys, json, time
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

KEYLEN = 32


def evp_key(pw: bytes, n: int) -> bytes:
    m, prev = b'', b''
    while len(m) < n:
        prev = hashlib.md5(prev + pw).digest()
        m += prev
    return m[:n]


def hkdf(key: bytes, salt: bytes, info: bytes, n: int) -> bytes:
    prk = hmac.new(salt, key, hashlib.sha1).digest()
    t, out, i = b'', b'', 1
    while len(out) < n:
        t = hmac.new(prk, t + info + bytes([i]), hashlib.sha1).digest()
        out += t
        i += 1
    return out[:n]


class SS:
    def __init__(self, host, port, pw, timeout=8):
        self.master = evp_key(pw.encode(), KEYLEN)
        self.s = socket.create_connection((host, port), timeout=timeout)
        self.s.settimeout(timeout)
        salt = os.urandom(KEYLEN)
        self.s.sendall(salt)
        self.aead = ChaCha20Poly1305(hkdf(self.master, salt, b'ss-subkey', KEYLEN))
        self.en = self.de = 0
        self.buf = b''

    def _n(self, i): return i.to_bytes(12, 'little')

    def send(self, data):
        self.s.sendall(self.aead.encrypt(self._n(self.en), struct.pack('>H', len(data)), None)); self.en += 1
        self.s.sendall(self.aead.encrypt(self._n(self.en), data, None)); self.en += 1

    def _need(self, n):
        while len(self.buf) < n:
            d = self.s.recv(65536)
            if not d: raise EOFError
            self.buf += d

    def recv(self):
        self._need(2 + 16)
        ln = struct.unpack('>H', self.aead.decrypt(self._n(self.de), self.buf[:18], None))[0]
        self.buf = self.buf[18:]
        self._need(ln + 16)
        d = self.aead.decrypt(self._n(self.de), self.buf[:ln + 16], None)
        self.buf = self.buf[ln + 16:]
        self.de += 1
        return d

    def close(self):
        try: self.s.close()
        except Exception: pass


def target_bytes(host, port):
    if len(host) <= 255:
        try:
            socket.inet_aton(host)
            return bytes([1]) + socket.inet_aton(host) + struct.pack('>H', port)
        except OSError:
            pass
    h = host.encode()
    return bytes([3, len(h)]) + h + struct.pack('>H', port)


def serve(local_port, node):
    ls = socket.socket(); ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(('127.0.0.1', local_port)); ls.listen(64)

    def handle(c):
        try:
            hdr = c.recv(2)
            if len(hdr) < 2 or hdr[0] != 5: c.close(); return
            c.recv(hdr[1])
            v, cmd, _, at = c.recv(4)
            if at == 1: host = socket.inet_ntoa(c.recv(4))
            elif at == 3: host = c.recv(c.recv(1)[0]).decode()
            else: host = socket.inet_ntop(socket.AF_INET6, c.recv(16))
            port = struct.unpack('>H', c.recv(2))[0]
            try:
                ss = SS(node['host'], node['port'], node['password'])
                ss.s.sendall(ss.aead.encrypt(ss._n(ss.en), struct.pack('>H', len(target_bytes(host, port))), None)); ss.en += 1
                ss.s.sendall(ss.aead.encrypt(ss._n(ss.en), target_bytes(host, port), None)); ss.en += 1
            except Exception:
                c.sendall(b'\x05\x05\x00\x01' + b'\x00'*6); c.close(); return
            c.sendall(b'\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00')

            def up():
                try:
                    while True:
                        d = c.recv(65536)
                        if not d: break
                        ss.send(d)
                except Exception: pass
                finally:
                    try: ss.s.shutdown(socket.SHUT_WR)
                    except Exception: pass

            threading.Thread(target=up, daemon=True).start()
            try:
                while True:
                    d = ss.recv()
                    if not d: break
                    c.sendall(d)
            except Exception: pass
            ss.close(); c.close()
        except Exception:
            try: c.close()
            except Exception: pass

    while True:
        try:
            c, _ = ls.accept()
        except Exception:
            break
        threading.Thread(target=handle, args=(c,), daemon=True).start()


if __name__ == '__main__':
    nodes = json.load(open(sys.argv[1]))
    port = int(sys.argv[2])
    node = nodes[int(sys.argv[3]) if len(sys.argv) > 3 else 0]
    sys.stderr.write(f"node {node['label']} {node['host']}:{node['port']}\n")
    serve(port, node)
