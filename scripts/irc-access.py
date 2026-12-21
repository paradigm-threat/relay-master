#!/usr/bin/env python3
"""Print the IRC channel access implied by catalog/repos/<repo>.json `access` blocks.

The `access` block is the only place owners and writers are listed. Channel operators are the owners, voiced
users are the writers (an owner is not repeated as voiced); `fleet.manage` accounts from permissions.json are
admins and are opped in every repo channel. A channel maps to its repo through catalog/irc-channels.json.

  irc-access.py                 one line per channel: "#chan +o a,b +v c"
  irc-access.py --chanserv      ChanServ AMODE commands to apply (Ergo: `CS AMODE #chan +o account`)
"""
import argparse
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def load(rel):
    return json.loads((ROOT / rel).read_text())


def norm(s):
    return str(s).strip().lower()


def access_for(repo_row, admins):
    a = repo_row.get("access") or {}
    ops = sorted({norm(x) for x in a.get("owners", []) if norm(x)} | set(admins))
    voice = sorted({norm(x) for x in a.get("writers", []) if norm(x)} - set(ops))
    return ops, voice


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--chanserv", action="store_true")
    args = ap.parse_args()
    perms = load("catalog/permissions.json").get("users", {})
    admins = sorted(norm(u) for u, e in perms.items() if "fleet.manage" in e.get("grants", []))
    channels = load("catalog/irc-channels.json").get("channels", {})
    for chan, c in sorted(channels.items()):
        repo = c.get("repo")
        if not repo:
            continue
        f = ROOT / "catalog/repos" / f"{repo}.json"
        if not f.is_file():
            continue
        row = json.loads(f.read_text())
        if not row.get("access"):
            continue
        ops, voice = access_for(row, admins)
        if args.chanserv:
            for a in ops:
                print(f"CS AMODE {chan} +o {a}")
            for a in voice:
                print(f"CS AMODE {chan} +v {a}")
        else:
            print(f"{chan} +o {','.join(ops)} +v {','.join(voice)}".rstrip())


if __name__ == "__main__":
    main()
