#!/usr/bin/env python3
"""dsh_upgrade — dsh 版本升级的规范化工具（本分叉私有）。

用法（在 Linux x86_64 上，先用 npm 装好两棵干净树）：

  # 1) 试跑：我们当前的 Android 补丁序列在“新版”树上哪些能直接套上
  python3 -I runtime/tools/dsh_upgrade.py triage \
      --new /root/dsh-up/p030 --patches runtime/patches --target android

  # 2) 三方合并重放：把每个补丁的“改动”用 git merge-file 迁移到新版树上
  #    base=旧版打补丁前/后（旧树），ours=新版树；干净的生成新 diff，冲突的列出
  python3 -I runtime/tools/dsh_upgrade.py rebase \
      --old /root/dsh-up/p022 --new /root/dsh-up/p030 \
      --patches runtime/patches --target android --out /root/dsh-up/rebased

产出的 rebased/*.diff 保留原补丁头部注释，hunk 重新生成；把冲突处理完后，用
`python3 -I runtime/lib/rtbuild.py patch-dsh --prefix <clean-new-tree> \
   --dsh-version <ver> --target android --record` 重新记录 pins。

分成三类（见 runtime/patches/categories.json）：
  env       Android/PRoot 环境适配 —— 升级时优先保留并重写
  app       本 App 产品功能依赖 —— 应尽量迁出引擎（bridge/MCP/插件/App 代码），迁出即删
  upstream  旧版引擎的上游 bug 修复 —— 新版已修就删，不再往新版本搬
补丁名以 companion- 开头的属于已删除的伙伴功能，不在本工具处理。
"""
import argparse
import difflib
import io
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "lib"))
import rtbuild as R  # noqa: E402


def load_names(patches, target):
    pins = json.load(io.open(os.path.join(patches, "pins.json"), encoding="utf-8"))
    names, _ = R.select_dsh_patches(pins, patches, target)
    return pins, names


def comment_lines(text):
    return [l for l in text.splitlines() if l.startswith("#")]


def read(path):
    with open(path, "rb") as f:
        return f.read()


def cmd_triage(args):
    pins, names = load_names(args.patches, args.target)
    prefix = os.path.abspath(args.new)
    ok, fail = [], []
    work = {}  # rel -> bytes (只在内存里串行套用)

    def get(rel):
        if rel not in work:
            work[rel] = read(os.path.join(prefix, rel))
        return work[rel]

    for name in names:
        if name.startswith("companion-"):
            continue
        text = io.open(os.path.join(args.patches, name), encoding="utf-8").read()
        diff = R.parse_unified_diff(text)
        pending = {}
        err = None
        for rel, hunks in diff:
            p = os.path.join(prefix, rel)
            if not os.path.isfile(p):
                err = "missing " + rel
                break
            try:
                pending[rel] = R.apply_hunks(get(rel).decode("utf-8"), hunks, name + " " + rel).encode("utf-8")
            except SystemExit as e:
                err = str(e).replace("\n", " ")
                break
            except Exception as e:  # noqa: BLE001
                err = "%s: %s" % (rel, e)
                break
        if err:
            fail.append({"name": name, "error": err})
            print("FAIL", name, "||", err[:200])
        else:
            work.update(pending)
            ok.append(name)
            print("ok  ", name)
    if args.report:
        json.dump({"ok": ok, "fail": fail}, io.open(args.report, "w", encoding="utf-8"), indent=1, ensure_ascii=False)
    print("== %d ok, %d fail, %d total" % (len(ok), len(fail), len(ok) + len(fail)))


def cmd_rebase(args):
    """在旧树（顺序打补丁）与新树之间做逐补丁三方合并。"""
    pins, names = load_names(args.patches, args.target)
    old, new = os.path.abspath(args.old), os.path.abspath(args.new)
    out = os.path.abspath(args.out)
    os.makedirs(out, exist_ok=True)
    cats = {}
    cpath = os.path.join(args.patches, "categories.json")
    if os.path.isfile(cpath):
        cats = json.load(io.open(cpath, encoding="utf-8")).get("patches", {})

    # 旧树链：为每个补丁记录它触及文件的 before/after（只在内存里）
    chain = []
    mem = {}

    def oldget(rel):
        if rel not in mem:
            mem[rel] = read(os.path.join(old, rel))
        return mem[rel]

    for name in names:
        text = io.open(os.path.join(args.patches, name), encoding="utf-8").read()
        diff = R.parse_unified_diff(text)
        snaps = {}
        for rel, hunks in diff:
            before = oldget(rel)
            after = R.apply_hunks(before.decode("utf-8"), hunks, name + " " + rel).encode("utf-8")
            snaps[rel] = (before, after)
            mem[rel] = after
        chain.append((name, text, snaps))

    # 新树链
    thew = {}

    def newget(rel):
        if rel not in thew:
            thew[rel] = read(os.path.join(new, rel))
        return thew[rel]

    ok, conflicts = [], []
    skipped_old = []
    for name, text, snaps in chain:
        if name.startswith("companion-"):
            continue
        if name in skipped_old:
            continue
        if any(not os.path.isfile(os.path.join(new, rel)) for rel in snaps):
            conflicts.append({"name": name, "file": None, "note": "target file missing in new tree"})
            print("CONFLICT(missing)", name)
            continue
        pending, bad = {}, None
        for rel, (base, other) in snaps.items():
            ours = newget(rel)
            if base == other:
                pending[rel] = ours
                continue
            with tempfile.TemporaryDirectory() as td:
                po, pb, pt = (os.path.join(td, x) for x in ("ours", "base", "other"))
                open(po, "wb").write(ours)
                open(pb, "wb").write(base)
                open(pt, "wb").write(other)
                merged = subprocess.run(["git", "merge-file", "-p", po, pb, pt], stdout=subprocess.PIPE)
            if merged.returncode != 0:
                bad = (rel, merged.returncode)
                cf = os.path.join(out, "conflicts")
                os.makedirs(cf, exist_ok=True)
                open(os.path.join(cf, name + ".txt"), "wb").write(merged.stdout)
                break
            pending[rel] = merged.stdout
        if bad:
            conflicts.append({"name": name, "file": bad[0], "conflicts": bad[1]})
            print("CONFLICT", name, bad[0], bad[1])
            continue
        # 生成新 diff
        chunks = []
        for rel in snaps:
            if snaps[rel][0] == snaps[rel][1]:
                continue
            a = newget(rel).decode("utf-8").splitlines(keepends=True)
            b = pending[rel].decode("utf-8").splitlines(keepends=True)
            d = list(difflib.unified_diff(a, b, "a/" + rel, "b/" + rel, n=3))
            if d:
                chunks.append("".join(d))
        if chunks:
            header = "".join(l + "\n" for l in comment_lines(text))
            io.open(os.path.join(out, name), "w", encoding="utf-8", newline="\n").write(header + "".join(chunks))
            thew.update(pending)
            ok.append(name)
            print("rebased", name, "(%s)" % cats.get(name, "?"))
    print("== %d rebased, %d conflicts (见 %s/conflicts/)" % (len(ok), len(conflicts), out))
    json.dump({"rebased": ok, "conflicts": conflicts, "categories": cats},
              io.open(os.path.join(out, "report.json"), "w", encoding="utf-8"), indent=1, ensure_ascii=False)


def main():
    ap = argparse.ArgumentParser(description="dsh 版本升级辅助（triage / rebase）")
    sub = ap.add_subparsers(dest="cmd", required=True)
    t = sub.add_parser("triage")
    t.add_argument("--new", required=True)
    t.add_argument("--patches", required=True)
    t.add_argument("--target", default="android")
    t.add_argument("--report")
    t.set_defaults(fn=cmd_triage)
    r = sub.add_parser("rebase")
    r.add_argument("--old", required=True, help="旧版干净 node_modules 树（未打补丁）")
    r.add_argument("--new", required=True, help="新版干净 node_modules 树")
    r.add_argument("--patches", required=True)
    r.add_argument("--target", default="android")
    r.add_argument("--out", required=True)
    r.set_defaults(fn=cmd_rebase)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
