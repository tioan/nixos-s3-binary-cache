# Upload what a set of store paths needs beyond an upstream cache to a Nix
# binary cache in an S3 bucket, and prune the bucket.
#
# `nix copy` always copies whole closures, i.e. mostly paths every host gets
# from cache.nixos.org anyway. So it copies into a local file:// stage
# (signed, incremental, pruned to the current closures), and rclone uploads
# only the paths no upstream signature vouches for - those this host built.
# Afterwards the bucket is pruned the same way, but only objects older than
# --prune-days: a host can still be on the previous configuration.
#
# The rclone remote is configured through RCLONE_CONFIG_<NAME>_* variables
# (no config file is read). `nix` comes from PATH, so the caller's Nix is the
# one that reads its store.

import argparse
import json
import re
from datetime import datetime, timedelta, timezone
import subprocess
import tempfile
from pathlib import Path

parser = argparse.ArgumentParser(
    prog="s3-binary-cache-upload",
    description="Upload the paths of the given closures that no upstream "
    "signature vouches for to an S3 binary cache, then prune the bucket.")
parser.add_argument("--stage", required=True, type=Path,
                    help="local directory for the signed file:// stage (kept between runs)")
parser.add_argument("--remote", required=True,
                    help="rclone remote and bucket, e.g. nixcache:nix-cache")
parser.add_argument("--signing-key", required=True,
                    help="file with the cache's secret signing key")
parser.add_argument("--prune-days", required=True, type=int,
                    help="delete objects no current closure references once they are this old")
parser.add_argument("--upstream-key", action="append", dest="upstream_keys",
                    metavar="NAME",
                    help="name of an upstream signing key; paths it signed are not uploaded "
                    "(repeatable; default: cache.nixos.org-1)")
parser.add_argument("--priority", type=int, default=50,
                    help="priority written to nix-cache-info (default: 50)")
parser.add_argument("roots", nargs="+", metavar="STORE-PATH")
args = parser.parse_args()

upstream = [k + ":" for k in (args.upstream_keys or ["cache.nixos.org-1"])]
stage = args.stage
remote = args.remote


def run(*cmd, capture=False):
    r = subprocess.run(cmd, check=True, text=True,
                       stdout=subprocess.PIPE if capture else None)
    return r.stdout


def rclone(*cmd):
    run("rclone", "--config", "/dev/null", *cmd)


def narinfo_name(path):
    return Path(path).name.split("-", 1)[0] + ".narinfo"


def nar_url(narinfo):
    for line in (stage / narinfo).read_text().splitlines():
        if line.startswith("URL: "):
            return line[len("URL: "):]
    raise SystemExit(f"{narinfo}: no URL line")


def files_from(names):
    f = tempfile.NamedTemporaryFile("w", delete=False, suffix=".txt")
    f.write("".join(n + "\n" for n in sorted(names)))
    f.close()
    return f.name


info = json.loads(run("nix", "path-info", "--json", "--json-format", "1",
                      "--recursive", *args.roots, capture=True))
own = [p for p, v in info.items()
       if not any(s.startswith(k) for s in v.get("signatures") or [] for k in upstream)]
print(f"{len(info)} paths in the closures, {len(own)} not signed upstream")

stage.mkdir(parents=True, exist_ok=True)
run("nix", "copy", "--to",
    f"file://{stage}?compression=zstd&secret-key={args.signing_key}", *args.roots)

# The stage: drop what no current closure references.
keep_stage = {narinfo_name(p) for p in info}
keep_stage |= {nar_url(n) for n in keep_stage}
for f in list(stage.glob("*.narinfo")) + list(stage.glob("nar/*")):
    rel = str(f.relative_to(stage))
    if rel not in keep_stage:
        f.unlink()

# NARs before narinfos, so no narinfo is ever visible without its NAR.
narinfos = {narinfo_name(p) for p in own}
nars = {nar_url(n) for n in narinfos}
rclone("copy", "--ignore-existing", "--files-from", files_from(nars),
       str(stage), remote)
rclone("copy", "--ignore-existing", "--files-from", files_from(narinfos),
       str(stage), remote)
with tempfile.NamedTemporaryFile("w", suffix="-nix-cache-info") as cache_info:
    cache_info.write("StoreDir: /nix/store\nWantMassQuery: 1\n"
                     f"Priority: {args.priority}\n")
    cache_info.flush()
    rclone("copyto", cache_info.name, f"{remote}/nix-cache-info")

# The bucket: narinfos before NARs, the reverse of the upload. The age check
# is done here because rclone refuses --min-age next to --files-from.
listing = json.loads(run("rclone", "--config", "/dev/null", "lsjson",
                         "--recursive", "--files-only", remote, capture=True))
cutoff = datetime.now(timezone.utc) - timedelta(days=args.prune_days)
keep = narinfos | nars | {"nix-cache-info"}
stale = [o["Path"] for o in listing if o["Path"] not in keep]
# ModTime carries nanoseconds, which fromisoformat rejects: drop the
# fraction, keep the offset.


def modified(o):
    return datetime.fromisoformat(re.sub(r"\.\d+", "", o["ModTime"]))


old = [o["Path"] for o in listing
       if o["Path"] not in keep and modified(o) < cutoff]
for batch in ([n for n in old if n.endswith(".narinfo")],
              [n for n in old if not n.endswith(".narinfo")]):
    if batch:
        rclone("delete", "--files-from", files_from(batch), remote)
print(f"uploaded up to {len(narinfos)} paths; {len(stale)} stale objects, "
      f"{len(old)} of them older than {args.prune_days} days deleted")
