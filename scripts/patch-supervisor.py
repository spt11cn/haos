#!/usr/bin/env python3
"""把 Supervisor 源码里的版本源 URL 换掉。

用法: patch-supervisor.py <path/to/const.py>
环境变量: META_URL
"""
import os
import re
import sys

CONST = "URL_HASSIO_VERSION"


def main() -> int:
    if len(sys.argv) != 2:
        print("用法: patch-supervisor.py <const.py>", file=sys.stderr)
        return 2
    path = sys.argv[1]
    url = os.environ.get("META_URL", "").strip()
    if not url.startswith("https://"):
        print(f"META_URL 不合法: {url!r}", file=sys.stderr)
        return 2

    with open(path, encoding="utf-8") as f:
        src = f.read()

    pattern = rf'^{CONST} = .*$'
    new, count = re.subn(pattern, f'{CONST} = "{url}"', src, count=1, flags=re.M)
    if count != 1:
        print(f"没能在 {path} 里定位 {CONST}（匹配 {count} 处）", file=sys.stderr)
        return 1

    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(new)

    # 语法自检：防止把 Python 文件改坏导致 Supervisor 起不来
    compile(new, path, "exec")

    for line in new.splitlines():
        if line.startswith(CONST):
            print(f"新值: {line}")
    print("补丁完成，语法校验通过")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
