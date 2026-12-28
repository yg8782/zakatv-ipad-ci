import time, subprocess
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"
for dom in ("missav.ws", "missav.ai", "missav.live", "missav123.com"):
    for i in range(3):
        p = subprocess.run(["curl", "-s", "-m", "25", "-A", UA, "--compressed",
                            "-H", "Accept-Language: zh-CN,zh;q=0.9", "-w", "\n__C__%{http_code}",
                            "https://%s/dm817/uncensored-leak" % dom], capture_output=True).stdout.decode("utf-8", "ignore")
        code = p.rsplit("__C__", 1)[-1].strip() if "__C__" in p else "?"
        body = p.rsplit("\n__C__", 1)[0]
        print(dom, "try", i, "code", code, "len", len(body), "thumb", body.count("thumbnail group"),
              "cf", ("Just a moment" in body))
        if body.count("thumbnail group") > 0:
            break
        time.sleep(5)
