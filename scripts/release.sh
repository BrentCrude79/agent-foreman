#!/usr/bin/env bash
# Build the release archives of one version from a clean checkout at its tag (or any commit).
# usage: scripts/release.sh <version, for example v0.1.2> <output folder>
# Needs Go, git, tar and either zip or python3. Runs nothing it built, uploads nothing.
# Reproducible: CGO off, -trimpath, no build id; every archive member gets the commit's time.
set -euo pipefail
cd "$(dirname "$0")/.."
V=${1:-}; OUT=${2:-}
[[ "$V" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9a-z.]+)?$ ]] && [ -n "$OUT" ] || { echo "usage: $0 vX.Y.Z <output folder>"; exit 2; }
[ -z "$(git status --porcelain)" ] || { echo "the checkout has changes; commit or remove them first"; exit 1; }
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
[ -z "$(ls -A "$OUT")" ] || { echo "$OUT is not empty"; exit 1; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
export CGO_ENABLED=0 GOFLAGS= GOWORK=off GOTOOLCHAIN=local SOURCE_DATE_EPOCH
SOURCE_DATE_EPOCH=$(git log -1 --format=%ct)
PY=${PYTHON:-$(command -v python3 || command -v python || true)}; [ -n "$PY" ] || { echo "python3 is needed to write the archives"; exit 1; }
cat > "$W/pack.py" <<'P'
# pack.py <archive> <folder name in the archive> <file>...: fixed order, times, owners and modes
import gzip, io, os, sys, tarfile, time, zipfile
arc, top, files = sys.argv[1], sys.argv[2], sorted(sys.argv[3:], key=os.path.basename)
t = int(os.environ["SOURCE_DATE_EPOCH"])
def mode(n): return 0o755 if n in ("foreman", "foreman.exe") else 0o644
if arc.endswith(".zip"):
    with zipfile.ZipFile(arc, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for f in files:
            n = os.path.basename(f)
            i = zipfile.ZipInfo(top + "/" + n, time.gmtime(t)[:6])
            i.compress_type = zipfile.ZIP_DEFLATED; i.create_system = 3; i.external_attr = (0o100000 | mode(n)) << 16
            with open(f, "rb") as h: z.writestr(i, h.read())
else:
    b = io.BytesIO()
    with tarfile.open(fileobj=b, mode="w", format=tarfile.USTAR_FORMAT) as z:
        for f in files:
            n = os.path.basename(f); i = tarfile.TarInfo(top + "/" + n)
            i.size = os.path.getsize(f); i.mtime = t; i.mode = mode(n)
            with open(f, "rb") as h: z.addfile(i, h)
    with open(arc, "wb") as o, gzip.GzipFile(filename="", mode="wb", fileobj=o, compresslevel=9, mtime=t) as g: g.write(b.getvalue())
P
for f in LICENSE NOTICE THIRD_PARTY_NOTICES.txt README.md; do git show "HEAD:$f" > "$W/$f"; done
for p in windows/amd64/windows-x64 windows/arm64/windows-arm64 darwin/arm64/macos-arm64 darwin/amd64/macos-x64 linux/amd64/linux-x64 linux/arm64/linux-arm64; do
  IFS=/ read -r os arch name <<< "$p"; b=$W/$name; mkdir "$b"; x=foreman; e=tar.gz
  [ "$os" != windows ] || { x=foreman.exe; e=zip; }
  GOOS=$os GOARCH=$arch go build -trimpath -ldflags "-s -w -buildid=" -o "$b/$x" .
  "$PY" "$W/pack.py" "$OUT/agent-foreman-$V-$name.$e" "agent-foreman-$V-$name" "$b/$x" "$W/LICENSE" "$W/NOTICE" "$W/THIRD_PARTY_NOTICES.txt" "$W/README.md"
  echo "$name ok"
done
cd "$OUT"; if command -v sha256sum > /dev/null; then sha256sum -- *.zip *.tar.gz; else shasum -a 256 -- *.zip *.tar.gz; fi | sed 's/ \*/  /' > "$W/sums"; mv "$W/sums" SHA256SUMS
cat SHA256SUMS; go version
