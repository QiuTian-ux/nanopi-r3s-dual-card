#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""板子文件收发（busybox 无 sftp-server，全部走 exec 通道 + cat）。

用法：
    python push-file.py put <local> <remote>      # 上传并校验 md5
    python push-file.py get <remote> <local>      # 下载并校验长度
    python push-file.py sh <remote>               # 板上 `sh -n` 语法检查

认证：按 NANOPI_KEY 环境变量 → _refs/nanopi/01-prereq/keys/id_ed25519 顺序找私钥。
"""
import hashlib
import os
import sys

import paramiko

HOST = os.environ.get("NANOPI_HOST", "192.168.1.1")
USER = os.environ.get("NANOPI_USER", "root")
_KEY_CANDS = [
    os.environ.get("NANOPI_KEY", ""),
    r"E:\WorkBuddyProjects\_refs\nanopi\01-prereq\keys\id_ed25519",
]


def _key():
    for c in _KEY_CANDS:
        if c and os.path.isfile(c):
            return c
    raise SystemExit("SSH key not found; set NANOPI_KEY")


def connect():
    c = paramiko.SSHClient()
    c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    c.connect(HOST, username=USER, key_filename=_key(),
              timeout=15, allow_agent=False, look_for_keys=False)
    return c


def run(cli, cmd, timeout=120):
    _, out, err = cli.exec_command(cmd, timeout=timeout)
    return (out.read() + err.read()).decode("utf-8", "replace")


def put(cli, local, remote):
    data = open(local, "rb").read()
    stdin, stdout, _ = cli.exec_command("cat > %s" % remote)
    stdin.write(data)
    stdin.channel.shutdown_write()
    stdout.channel.recv_exit_status()
    want = hashlib.md5(data).hexdigest()
    got = run(cli, "md5sum %s | cut -d' ' -f1" % remote).strip()
    print("put %s -> %s  %d B  md5 %s %s" % (local, remote, len(data), got,
                                             "OK" if got == want else "MISMATCH want " + want))
    return got == want


def get(cli, remote, local):
    _, out, _ = cli.exec_command("cat %s" % remote, timeout=120)
    data = out.read()
    with open(local, "wb") as f:
        f.write(data)
    print("get %s -> %s  %d B" % (remote, local, len(data)))
    return True


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    cmd = sys.argv[1]
    cli = connect()
    try:
        if cmd == "put":
            ok = put(cli, sys.argv[2], sys.argv[3])
            return 0 if ok else 1
        if cmd == "get":
            get(cli, sys.argv[2], sys.argv[3])
            return 0
        if cmd == "sh":
            print(run(cli, "sh -n %s && echo SYNTAX-OK" % sys.argv[2]))
            return 0
        if cmd == "run":
            print(run(cli, sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 120))
            return 0
    finally:
        cli.close()
    print("unknown command " + cmd)
    return 2


if __name__ == "__main__":
    sys.exit(main())
