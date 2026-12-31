#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""最小 Shadowsocks AEAD 客户端（只测连通，不进 App）
用途：实测节点池里哪几个节点能把 googlevideo 分片真拉下来。
"""
import socket, ssl, hashlib, hmac, sys, time, struct, json
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
import os

METHODS = {'chacha20-ietf-poly1305': 32}


def evp_bytes_to_key(password: bytes, key_len: int) -> bytes:
    m = b''
    prev = b''
    while len(m) < key_len:
        prev = hashlib.md5(prev + password).digest()
        m += prev
    return m[:key_len]


def hkdf_sha1(key: bytes, salt: bytes, info: bytes, length: int) -> bytes:
    prk = hmac.new(salt, key, hashlib.sha1).digest()
    t = b''
    out = b''
    i = 1
    while len(out) < length:
        t = hmac.new(prk, t + info + bytes([i]), hashlib.sha1).digest()
        out += t
        i += 1
    return out[:length]


class SsClient:
    def __init__(self, host, port, password, method='chacha20-ietf-poly1305', timeout=6.0):
        self.key_len = METHODS[method]
        self.master = evp_bytes_to_key(password.encode(), self.key_len)
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.settimeout(timeout)
        self.salt = os.urandom(self.key_len)
        self.subkey = hkdf_sha1(self.master, self.salt, b'ss-subkey', self.key_len)
        self.aead = ChaCha20Poly1305(self.subkey)
        self.sock.sendall(self.salt)
        self.enc_n = 0
        self.dec_n = 0

    def _nonce(self, n):
        return n.to_bytes(12, 'little')

    def send(self, data: bytes):
        ln = struct.pack('>H', len(data))
        self.sock.sendall(self.aead.encrypt(self._nonce(self.enc_n), ln, None))
        self.enc_n += 1
        self.sock.sendall(self.aead.encrypt(self._nonce(self.enc_n), data, None))
        self.enc_n += 1

    def _recv_exact(self, n):
        buf = b''
        while len(buf) < n:
            d = self.sock.recv(n - len(buf))
            if not d:
                raise EOFError('closed')
            buf += d
        return buf

    def recv(self) -> bytes:
        hdr = self._recv_exact(2 + 16)
        ln = struct.unpack('>H', self.aead.decrypt(self._nonce(self.dec_n), hdr, None))[0]
        self.dec_n += 1
        body = self._recv_exact(ln + 16)
        data = self.aead.decrypt(self._nonce(self.dec_n), body, None)
        self.dec_n += 1
        return data

    def close(self):
        try:
            self.sock.close()
        except Exception:
            pass


def fetch_via(node, url, want_bytes=200_000, timeout=8.0, tls=True):
    """经节点拉一个 https 地址，返回 (状态码或错误, 字节数, 耗时)"""
    host, port, target_host, target_port, path = split_url(url)
    t0 = time.time()
    try:
        c = SsClient(node['host'], node['port'], node['password'], node.get('method', 'chacha20-ietf-poly1305'),
                     timeout=timeout)
    except Exception as e:
        return ('CONNECT_FAIL:' + type(e).__name__, 0, time.time() - t0)
    try:
        s = c
        if tls:
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            raw = RawSock(c)
            s = ctx.wrap_socket(raw, server_hostname=target_host)
        req = (f'GET {path} HTTP/1.1\r\nHost: {target_host}\r\n'
               f'User-Agent: ZakaTV-iPad/1.0\r\nConnection: close\r\n\r\n').encode()
        if isinstance(s, RawSock):
            c.send(req)
        else:
            s.sendall(req)
        got = b''
        first = True
        status = None
        while len(got) < want_bytes:
            if isinstance(s, RawSock):
                d = c.recv()
            else:
                d = s.recv(65536)
            if not d:
                break
            got += d
            if first and b'\r\n' in got:
                line = got.split(b'\r\n')[0].decode('latin1')
                status = line.split(' ')[1] if ' ' in line else line
                first = False
            if status and status != '200':
                break
        return (status or 'NO_STATUS', len(got), time.time() - t0)
    except Exception as e:
        return ('ERR:' + type(e).__name__, 0, time.time() - t0)
    finally:
        c.close()


class RawSock:
    """把 SS 客户端伪装成 socket，供 ssl.wrap_socket 用"""
    def __init__(self, c):
        self.c = c

    def recv(self, n=65536):
        return self.c.recv()

    def sendall(self, data):
        self.c.send(data)

    def send(self, data):
        self.c.send(data)
        return len(data)

    def settimeout(self, t):
        self.c.sock.settimeout(t)

    def close(self):
        self.c.close()

    def fileno(self):
        return self.c.sock.fileno()

    def getpeercert(self, binary_form=False):
        return None


def split_url(url):
    u = url
    assert u.startswith('https://') or u.startswith('http://')
    scheme, rest = u.split('://', 1)
    hostpart, _, path = rest.partition('/')
    if ':' in hostpart:
        h, p = hostpart.rsplit(':', 1)
        port = int(p)
    else:
        h, port = hostpart, (443 if scheme == 'https' else 80)
    return (None, None, h, port, '/' + path)


if __name__ == '__main__':
    nodes = json.load(open(sys.argv[1]))
    url = sys.argv[2]
    for n in nodes:
        st, nb, sec = fetch_via(n, url)
        print(f"{n['label']:<28} {st:<10} {nb:>9} bytes  {sec:5.2f}s", flush=True)
