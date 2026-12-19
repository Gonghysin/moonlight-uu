#!/usr/bin/env python3
"""生成隐私屏解锁口令的哈希（PBKDF2-SHA256），写到标准输出。

口令来源二选一：
  make-unlock-hash.py                      # 交互输入（不回显）
  make-unlock-hash.py --file PATH --line N # 取文件第 N 行（不打印明文）

输出格式：pbkdf2-sha256$迭代次数$盐hex$哈希hex
Windows 被控机把它放到 C:\\ProgramData\\UUPrivacy\\unlock.hash 后，
黑屏只认这个口令，不再校验 Windows 登录密码。
"""
import argparse
import getpass
import hashlib
import os
import sys

ITERATIONS = 200000

parser = argparse.ArgumentParser()
parser.add_argument("--file")
parser.add_argument("--line", type=int, default=1)
args = parser.parse_args()

if args.file:
    with open(args.file, encoding="utf-8-sig") as f:
        lines = f.read().splitlines()
    if len(lines) < args.line or not lines[args.line - 1]:
        sys.exit("第 %d 行为空" % args.line)
    password = lines[args.line - 1]
else:
    password = getpass.getpass("解锁口令: ")
    if password != getpass.getpass("再输一次: "):
        sys.exit("两次不一致")

salt = os.urandom(16)
digest = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, ITERATIONS)
sys.stdout.write("pbkdf2-sha256$%d$%s$%s" % (ITERATIONS, salt.hex(), digest.hex()))
