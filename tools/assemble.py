"""Build the two standalone scripts and a reproducible, source-only release."""
import argparse
import hashlib
from pathlib import Path
import re
import subprocess
import zipfile

ROOT = Path(__file__).resolve().parents[1]
DOCS = "docs/FAKEDNS.md"
BODIES = {"network": "SCRIPT_EOF", "update": "EOS", "health": "HEALTH_EOF",
          "certificates": "CERT_SYNC_EOF", "backup": "BACKUP_EOF", "profiles": "CONFIGS_EOF"}
SHARED = {"dns": "DNS_TRANSACTION", "tuning": "TUNING", "transaction": "INSTALL_STATE"}


def replace(value, start, end, contents):
    i = value.index(start) + len(start)
    j = value.index(end, i)
    return value[:i] + contents + value[j:]


def module(name):
    return (ROOT / "lib" / (name + ".sh")).read_text(encoding="utf-8").rstrip("\n") + "\n"


def merge(script, name):
    key = SHARED[name]
    marker = re.search(r"^# BEGIN " + key + r".*\n", script, re.M).group()
    return replace(script, marker, "# END " + key, module(name))


def scripts():
    installer = (ROOT / "install.sh").read_text(encoding="utf-8")
    manager = merge((ROOT / "nodego.sh").read_text(encoding="utf-8"), "dns")
    for name in SHARED:
        installer = merge(installer, name)
    for name, tag in BODIES.items():
        installer = replace(installer, "<<'" + tag + "'\n", "\n" + tag + "\n",
                            module(name).rstrip("\n"))
    manifest = (ROOT / "templates/manifest.tsv").read_text(encoding="utf-8").strip()
    installer = replace(installer, "<<'PRESETS'\n", "\nPRESETS\n", manifest)
    manager = replace(manager, "<<'MANAGER_PRESETS'\n", "\nMANAGER_PRESETS\n", manifest)
    assets = {DOCS: (ROOT / DOCS).read_bytes()}
    presets = {}
    for line in manifest.splitlines():
        if line and not line.startswith("#"):
            key = line.split("|")[0]
            if not re.fullmatch("[a-z0-9_-]+", key):
                raise ValueError(key)
            path = f"templates/{key}/index.html"
            assets[path] = (ROOT / path).read_bytes()
            presets[key] = hashlib.sha256(assets[path]).hexdigest()
    entries = "".join(f"        {k}) echo {v} ;;\n" for k, v in sorted(presets.items()))
    manager = replace(manager, "        # start:presets\n", "        # end:presets", entries)
    assets["nodego.sh"] = manager.encode()
    sums = "".join(f"        {name}) echo {hashlib.sha256(data).hexdigest()} ;;\n"
                   for name, data in sorted(assets.items()))
    installer = replace(installer, "        # start:sha\n", "        # end:sha", sums)
    return {"nodego.sh": manager.encode(), "install.sh": installer.encode()}


def release(path):
    names = subprocess.check_output(["git", "ls-files", "-z"], cwd=ROOT).decode().split("\0")
    prefix = "remnanode-installer/"
    files = {}
    for name in sorted(names):
        if name in ("README.md", "LICENSE", "install.sh", "nodego.sh", "CHANGELOG.md") or name.startswith(
                ("templates/", "lib/", "tools/", "docs/", "tests/")):
            src = ROOT / name
            if src.is_symlink() or not src.is_file():
                raise RuntimeError(f"Unexpected release entry {src}")
            files[name] = src.read_bytes()
    files["SHA256SUMS"] = "".join(f"{hashlib.sha256(v).hexdigest()}  {k}\n" for k, v in files.items()).encode()
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as z:
        for name, data in files.items():
            entry = zipfile.ZipInfo(prefix + name)
            entry.create_system = 3
            entry.external_attr = (0o100755 if name.endswith(".sh") else 0o100644) << 16
            z.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED)
    print(hashlib.sha256(path.read_bytes()).hexdigest(), path.name)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--zip", type=Path)
    opt = parser.parse_args()
    for name, data in scripts().items():
        target = ROOT / name
        if data != target.read_bytes():
            if opt.check:
                raise SystemExit(f"Run python3 tools/assemble.py to refresh {name}")
            target.write_bytes(data)
    if opt.zip:
        release(opt.zip)


if __name__ == "__main__":
    main()
