import re, subprocess
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"
h = subprocess.run(["curl", "-s", "-m", "30", "-A", UA, "--compressed",
                    "-H", "Accept-Language: zh-CN,zh;q=0.9",
                    "https://missav.ws/dm817/uncensored-leak"], capture_output=True).stdout.decode("utf-8", "ignore")
print("len", len(h), "thumb", h.count("thumbnail group"))
blocks = re.split(r'<div[^>]*class="thumbnail group"', h)[1:]
print("blocks", len(blocks))
i = h.find("thumbnail group")
print("CTX:", repr(h[max(0, i - 400):i + 600]))
if blocks:
    b = blocks[0]
    print("BLOCK0:", b[:600])
