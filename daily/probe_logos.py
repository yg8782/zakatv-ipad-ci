#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""找 8 大系列品牌的官网英文 logo（在 GitHub runner 上跑，本地网络到不了这些域名）。

做三件事：
  1. 抓每个品牌官网首页 HTML
  2. 从首页里挑 logo 候选（img/svg/href 里带 logo|brand 的，和 <header> 里第一个 svg/img）
  3. 把候选列表打出来（含尺寸、content-type），供下一步下载
"""
import re
import subprocess
import sys
import urllib.parse

SITES = {
    "blacked": "https://www.blacked.com/",
    "tushy": "https://www.tushy.com/",
    "deeper": "https://www.deeper.com/",
    "vixen": "https://www.vixen.com/",
    "slayed": "https://www.slayed.com/",
    "milfy": "https://www.milfy.com/",
    "wifey": "https://www.wifey.com/",
    "blacked_raw": "https://www.blackedraw.com/",
    "tushy_raw": "https://www.tushyraw.com/",
}

UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")


def curl(url, out=None, head=False):
    cmd = ["curl", "-sL", "--max-time", "40", "-A", UA,
           "-H", "Accept-Language: en-US,en;q=0.9"]
    if head:
        cmd += ["-o", "/dev/null", "-w", "%{http_code} %{content_type} %{size_download}"]
    elif out:
        cmd += ["-o", out]
    else:
        cmd += ["-w", "\n%{http_code}"]
    cmd.append(url)
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=90)
    return r.stdout


def main():
    for key, url in SITES.items():
        html = curl(url)
        body, _, code = html.rpartition("\n")
        print(f"\n===== {key} {url} -> {code.strip()} {len(body)} bytes")
        if len(body) < 2000:
            print("  (空/被挡)", body[:200].replace("\n", " "))
            continue
        import os
        os.makedirs("logo_html", exist_ok=True)
        path = f"logo_html/{key}.html"
        open(path, "w").write(body)

        # 0) 把所有自引用的 svg / logo 字样都记下来（logo 多半是 inline svg）
        svgs = set(re.findall(r'''(?:src|href)=["']([^"']+\.svg[^"']*)["']''', body, re.I))
        for u in sorted(svgs)[:20]:
            print("   svg:", u)

        # 1) 显式带 logo / brand 的图片地址
        cand = set()
        for m in re.finditer(r'''(?:src|srcset|data-src|href|content)=["']([^"']+\.(?:svg|png|webp|jpg|jpeg))["']''', body, re.I):
            u = m.group(1)
            if re.search(r'logo|brand|wordmark', u, re.I):
                cand.add(u)
        # 2) header 区块里的第一个 img / svg
        hm = re.search(r'<header[^>]*>(.{0,4000}?)</header>', body, re.S | re.I)
        if hm:
            for m in re.finditer(r'''(?:src|srcset|data-src)=["']([^"']+\.(?:svg|png|webp|jpg))["']''', hm.group(1), re.I):
                cand.add(m.group(1))
            if re.search(r'<svg', hm.group(1), re.I):
                cand.add("(header 内有 inline <svg>)")

        # 3) title / og:site_name 用来确认抓到的是真页面
        t = re.search(r'<title[^>]*>([^<]*)', body, re.I)
        print("  title:", (t.group(1).strip()[:80] if t else "?"))
        for u in sorted(cand)[:25]:
            if u.startswith("(header"):
                print("   •", u)
                continue
            full = urllib.parse.urljoin(url, u)
            print("   •", full)
    return 0


if __name__ == "__main__":
    sys.exit(main())
