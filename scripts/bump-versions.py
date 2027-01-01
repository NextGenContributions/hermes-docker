#!/usr/bin/env python3
"""Weekly version/digest bumper for hermes-docker.

Reads `# bump:` annotations in the Dockerfile and rewrites the pinned
``FROM`` lines / ``ARG`` values to the newest upstream release.

Annotation forms (comment immediately above the pinned line):

  # bump:docker image=<image> tag-pattern=<regex>
  FROM <image>:<tag>@sha256:<digest> AS <stage>
      -> newest tag matching tag-pattern whose OCI index has both
         linux/amd64 and linux/arm64 (resolved via `crane`).

  # bump:github-sha256 repo=<o/r> tag-prefix=<v|>
      asset-amd64=<name> asset-arm64=<name>
      ARG <X>_VERSION=... / ARG <X>_SHA256_AMD64=... / ARG <X>_SHA256_ARM64=...
      -> latest non-prerelease release; both assets downloaded, sha256 computed.
         `{ver}` in an asset name is replaced with the release version (for
         assets like cf-terraforming_0.33.0_linux_amd64.tar.gz).

  # bump:github-checksums repo=<o/r> tag-prefix=<v|>
      checksums=<file template with {ver}>
      ARG <X>_VERSION=...
      -> latest non-prerelease release; checksums file must reference
         both-arch assets (verified by name); only VERSION is rewritten
         (the Dockerfile verifies against the checksums file at build time).

  # bump:aws-cli          ARG AWS_CLI_VERSION / *_SHA256_{AMD64,ARM64}
  # bump:pypi package=<p> ARG <UPPER>_VERSION / <UPPER>_WHEEL_SHA256
  # bump:npm  package=<p> ARG <UPPER>_VERSION
  # bump:agy              ARG AGY_VERSION / AGY_BUILD / AGY_SHA512_*
  #                       (no public feed: warn + skip, never fail the run)
  # bump:python           ARG PYTHON_VERSION (x.y) — checked against PyPI
  #                       python releases is not a thing; warn + skip.
  # bump:nodejs           ARG NODE_VERSION / *_SHA256_{AMD64,ARM64}
  #                       -> newest v24.x from nodejs.org dist/index.json,
  #                       sha256s from that release's SHASUMS256.txt.
  # bump:npm  package=<p> arg=<STEM>
  #                       -> like above but the ARG stem is overridden
  #                       (hermes-docker calls the cf pin CF_CLI_VERSION).

Deliberately NOT bumped (manual, with the release PR): LIBREOFFICE_VERSION
and OPENSHELL_VERSION — their per-arch sha256s are inline in the RUN layers,
not ARG-pinned, and OpenShell is fleet-critical (bump deliberately, with the
fleet upgrade).

Per-tool fault isolation: a failing resolver is recorded in the summary
warnings and the run continues. Exit non-zero only if every resolver
failed or the Dockerfile came out syntactically broken.

Stdlib only, except `crane` (go-containerregistry) shelled out for OCI
resolution. Set GITHUB_TOKEN to avoid GitHub API rate limits.
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import urllib.request

UA = {"User-Agent": "hermes-docker-bump/1"}


def http_get(url, binary=False):
    req = urllib.request.Request(url, headers=UA)
    token = os.environ.get("GITHUB_TOKEN")
    if token and "api.github.com" in url:
        req.add_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(req, timeout=120) as r:
        data = r.read()
    return data if binary else data.decode("utf-8", "replace")


def http_json(url):
    return json.loads(http_get(url))


def sha256_of(url):
    h = hashlib.sha256()
    req = urllib.request.Request(url, headers=UA)
    with urllib.request.urlopen(req, timeout=600) as r:
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def ver_key(tag):
    nums = [int(x) for x in re.findall(r"\d+", tag)]
    return tuple(nums) if nums else (0,)


def crane(*args):
    r = subprocess.run(["crane", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"crane {' '.join(args)}: {r.stderr.strip()[:300]}")
    return r.stdout.strip()


# ---------------------------------------------------------------- resolvers

def resolve_docker(ann):
    image, pat = ann["image"], ann["tag-pattern"]
    tags = [t for t in crane("ls", image).splitlines() if re.match(pat, t)]
    tags.sort(key=ver_key, reverse=True)
    for tag in tags[:10]:
        ref = f"{image}:{tag}"
        man = json.loads(crane("manifest", ref))
        if "manifests" not in man:
            # mid-release / single-arch top tag: try the next matching tag
            continue
        archs = {
            f"{m['platform'].get('os')}/{m['platform'].get('architecture')}"
            for m in man["manifests"]
            if m.get("platform", {}).get("architecture") in ("amd64", "arm64")
        }
        if {"linux/amd64", "linux/arm64"} <= archs:
            return tag, crane("digest", ref).removeprefix("sha256:")
    raise RuntimeError(f"{image}: no multi-arch tag matching {pat} in top 10")


def gh_latest(repo):
    rel = http_json(f"https://api.github.com/repos/{repo}/releases/latest")
    if rel.get("prerelease"):
        raise RuntimeError(f"{repo}: latest release is a prerelease")
    return rel


def resolve_github_sha256(ann):
    rel = gh_latest(ann["repo"])
    tag = rel["tag_name"]
    prefix = ann.get("tag-prefix", "")
    version = tag[len(prefix):] if prefix and tag.startswith(prefix) else tag
    base = f"https://github.com/{ann['repo']}/releases/download/{tag}"
    return {
        "version": version,
        "sha_amd64": sha256_of(f"{base}/{ann['asset-amd64'].replace('{ver}', version)}"),
        "sha_arm64": sha256_of(f"{base}/{ann['asset-arm64'].replace('{ver}', version)}"),
    }


def resolve_github_checksums(ann):
    rel = gh_latest(ann["repo"])
    tag = rel["tag_name"]
    prefix = ann.get("tag-prefix", "")
    version = tag[len(prefix):] if prefix and tag.startswith(prefix) else tag
    fname = ann["checksums"].replace("{ver}", version)
    text = http_get(f"https://github.com/{ann['repo']}/releases/download/{tag}/{fname}")
    # Require both-arch assets referenced (gh: linux_amd64+linux_arm64;
    # reviewdog: Linux_x86_64+Linux_arm64). Generic check: an amd64-ish and
    # an arm64-ish token must both appear in the checksums file.
    low = text.lower()
    # Require Linux assets for both arches specifically: macOS/Windows entries
    # also contain "amd64"/"arm64" and would mask a missing linux_arm64 tarball.
    has_amd = re.search(r"linux[^\n]*(amd64|x86_64)", low)
    has_arm = re.search(r"linux[^\n]*arm64", low)
    if not (has_amd and has_arm):
        raise RuntimeError(f"{ann['repo']}: checksums file lacks Linux amd64+arm64 assets")
    return {"version": version}


def resolve_aws_cli():
    tags = http_json("https://api.github.com/repos/aws/aws-cli/tags?per_page=30")
    vs = [t["name"] for t in tags if re.match(r"^2\.\d+\.\d+$", t["name"])]
    if not vs:
        raise RuntimeError("aws-cli: no 2.x.y tag")
    ver = max(vs, key=ver_key)
    base = "https://awscli.amazonaws.com/awscli-exe-linux-{}-{}.zip"
    return {
        "version": ver,
        "sha_amd64": sha256_of(base.format("x86_64", ver)),
        "sha_arm64": sha256_of(base.format("aarch64", ver)),
    }


def resolve_pypi(package):
    d = http_json(f"https://pypi.org/pypi/{package}/json")
    ver = d["info"]["version"]
    for f in d["urls"]:
        if f["filename"].endswith("py3-none-any.whl"):
            return {"version": ver, "sha": f["digests"]["sha256"]}
    raise RuntimeError(f"{package}: no py3-none-any wheel on PyPI")


def resolve_npm(package):
    return {"version": http_json(f"https://registry.npmjs.org/{package}/latest")["version"]}


def resolve_agy():
    raise RuntimeError(
        "agy: no public version feed/endpoint found; AGY_* pins left unchanged "
        "(bump manually — see Dockerfile agy layer)"
    )


def resolve_nodejs():
    idx = http_json("https://nodejs.org/dist/index.json")
    ver = None
    for rel in idx:
        v = rel.get("version", "")
        if v.startswith("v24.") and rel.get("lts"):
            ver = v[1:]
            break
    if not ver:
        # fall back to the newest v24.x regardless of LTS flag
        vs = [r["version"][1:] for r in idx if r.get("version", "").startswith("v24.")]
        if not vs:
            raise RuntimeError("nodejs: no v24.x release in dist index")
        ver = max(vs, key=ver_key)
    sums = http_get(f"https://nodejs.org/dist/v{ver}/SHASUMS256.txt")
    out = {"version": ver}
    for arch, key in (("x64", "sha_amd64"), ("arm64", "sha_arm64")):
        m = re.search(rf"^([0-9a-f]{{64}})  node-v{re.escape(ver)}-linux-{arch}\.tar\.xz$",
                      sums, flags=re.M)
        if not m:
            raise RuntimeError(f"nodejs: SHASUMS256.txt lacks linux-{arch} for v{ver}")
        out[key] = m.group(1)
    return out


def resolve_python():
    raise RuntimeError(
        "python: no canonical patch-release feed checked here; "
        "PYTHON_VERSION left unchanged (bump manually)"
    )


RESOLVERS = {
    "docker": resolve_docker,
    "github-sha256": resolve_github_sha256,
    "github-checksums": resolve_github_checksums,
    "aws-cli": lambda ann: resolve_aws_cli(),
    "pypi": lambda ann: resolve_pypi(ann["package"]),
    "npm": lambda ann: resolve_npm(ann["package"]),
    "agy": lambda ann: resolve_agy(),
    "nodejs": lambda ann: resolve_nodejs(),
    "python": lambda ann: resolve_python(),
}



def stem_below(text, ann_line):
    """Return (stem) of the ARG <STEM>_VERSION= line immediately after the
    annotation. Bounded on purpose: scanning to EOF let a missing/renamed ARG
    overwrite the next tool's pins."""
    if not ann_line.strip():
        raise RuntimeError("apply_bump called without the annotation line")
    pos = text.find(ann_line.strip())
    if pos < 0:
        raise RuntimeError(f"annotation not found: {ann_line.strip()}")
    tail = text[pos + len(ann_line.strip()):]
    for line in tail.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.startswith("# bump:"):
            raise RuntimeError("another # bump: annotation follows before any ARG *_VERSION line")
        if stripped.startswith("#"):
            continue
        m = re.match(r"^ARG ([A-Z0-9_]+)_VERSION=", stripped)
        if not m:
            raise RuntimeError(f"first line after annotation is not an ARG *_VERSION line: {stripped[:60]!r}")
        return m.group(1)
    raise RuntimeError("no ARG *_VERSION line below annotation")

# ------------------------------------------------------------------- parsing

def parse_ann(line):
    # "# bump:<kind> k=v k=v ..."
    body = line.split("#", 1)[1].strip()
    parts = body.split()
    kind = parts[0].split(":", 1)[1]
    ann = {}
    for tok in parts[1:]:
        if "=" in tok:
            k, v = tok.split("=", 1)
            ann[k] = v
    return kind, ann


def set_arg(text, name, value):
    new, n = re.subn(rf"^ARG {name}=.*$", f"ARG {name}={value}", text, count=1, flags=re.M)
    if n != 1:
        raise RuntimeError(f"ARG {name} not found")
    return new


def arg_value(text, name):
    m = re.search(rf"^ARG {name}=(.*)$", text, flags=re.M)
    if not m:
        raise RuntimeError(f"ARG {name} not found")
    return m.group(1).strip()



def sync_smoke_expectations(smoke_path, dockerfile_text):
    """Bump tests/smoke.sh EXPECTED_<STEM>_VERSION defaults to match the
    Dockerfile ARGs. The smoke suite asserts exact tool versions, so a
    Dockerfile-only bump PR fails its own validation (and CI on main)."""
    import os
    if not smoke_path or not os.path.isfile(smoke_path):
        return 0
    text = open(smoke_path, encoding="utf-8").read()
    changed = 0
    for m in re.finditer(r"^ARG ([A-Z0-9_]+)_VERSION=(\S+)\s*$", dockerfile_text, flags=re.M):
        stem, ver = m.group(1), m.group(2)
        pat = re.compile(r'(EXPECTED_' + re.escape(stem) + r'_VERSION="\$\{EXPECTED_' + re.escape(stem) + r'_VERSION:-)[^}]*\}')
        def repl(mm, ver=ver):
            return mm.group(1) + ver + "}"
        new_text, n = pat.subn(repl, text)
        # count real changes only, not regex matches on unchanged lines
        changed += sum(1 for a, b in zip(text.splitlines(), new_text.splitlines()) if a != b)
        text = new_text
    if changed:
        open(smoke_path, "w", encoding="utf-8").write(text)
    return changed

# ---------------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dockerfile", default="Dockerfile")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--only", action="append", default=[])
    ap.add_argument("--skip", action="append", default=[])
    ap.add_argument("--summary-file")
    ap.add_argument("--smoke-file", default="tests/smoke.sh",
                    help="also sync EXPECTED_<ARG>_VERSION defaults here when the file exists")
    args = ap.parse_args()

    with open(args.dockerfile, encoding="utf-8") as f:
        text = f.read()
    lines = text.splitlines()

    # Map each annotation to the FROM/ARG block right below it.
    entries = []  # (kind, ann dict, line_index_of_annotation)
    for i, line in enumerate(lines):
        if line.strip().startswith("# bump:"):
            kind, ann = parse_ann(line)
            entries.append((kind, ann, i))

    rows, warnings = [], []
    out = text
    attempted = succeeded = applied = 0

    for kind, ann, _ in entries:
        name = ann.get("image") or ann.get("repo") or ann.get("package") or kind
        if args.only and name not in args.only and kind not in args.only:
            continue
        if args.skip and (name in args.skip or kind in args.skip):
            continue
        attempted += 1
        try:
            fn = RESOLVERS.get(kind)
            if fn is None:
                raise RuntimeError(f"unknown bump kind: {kind}")
            res = fn(ann)
        except Exception as e:  # per-tool fault isolation
            warnings.append(f"{name} ({kind}): skipped — {e}")
            rows.append((name, "skipped", str(e)[:120]))
            continue
        succeeded += 1
        try:
            label, old_desc, new_desc = apply_bump(out, kind, ann, res, lines[_])
            out = label
            applied += 1
            rows.append((name, old_desc, new_desc))
        except Exception as e:
            warnings.append(f"{name} ({kind}): apply failed — {e}")
            rows.append((name, "error", str(e)[:120]))

    # Sanity: every digest-pinned FROM must carry a full 64-hex sha256
    # (`FROM img@sha256:<digest> AS <stage>`; the old regex required end-of-line
    # right after the digest and therefore matched none of these lines).
    for m in re.finditer(r"^FROM (\S+)@sha256:(\S*)(?:\s+AS\s+\S+)?\s*$", out, flags=re.M | re.I):
        if not re.fullmatch(r"[0-9a-fA-F]{64}", m.group(2)):
            print(f"error: corrupted digest in: {m.group(0)}", file=sys.stderr)
            return 2

    if attempted and applied == 0:
        print("error: every resolver failed (or no pin could be applied)", file=sys.stderr)
        return 1

    summary = ["| Tool | Was | Now |", "| --- | --- | --- |"]
    for name, old, new in rows:
        summary.append(f"| {name} | {old} | {new} |")
    if warnings:
        summary += ["", "## Warnings / skipped", ""] + [f"- {w}" for w in warnings]
    summary_text = "\n".join(summary) + "\n"
    print(summary_text)

    if args.summary_file:
        with open(args.summary_file, "w", encoding="utf-8") as f:
            f.write(summary_text)

    if args.dry_run:
        print("--dry-run: Dockerfile not written")
        return 0

    with open(args.dockerfile, "w", encoding="utf-8") as f:
        f.write(out)
    if sync_smoke_expectations(args.smoke_file, out):
        print(f"synced {args.smoke_file} EXPECTED_*_VERSION defaults to the bumped ARGs")
    return 0


def apply_bump(text, kind, ann, res, ann_line=''):
    """Rewrite pins in `text`; return (new_text, old_desc, new_desc)."""
    if kind == "docker":
        image = ann["image"]
        m = re.search(
            rf"^FROM {re.escape(image)}:([^@\s]+)@sha256:([0-9a-f]+)(.*)$",
            text, flags=re.M)
        if not m:
            raise RuntimeError(f"FROM {image}:... not found")
        old = f"{m.group(1)}@{m.group(2)[:12]}"
        new_line = f"FROM {image}:{res[0]}@sha256:{res[1]}{m.group(3)}"
        text = text[:m.start()] + new_line + text[m.end():]
        return text, old, f"{res[0]}@{res[1][:12]}"

    if kind == "github-sha256":
        stem = stem_below(text, ann_line)
        if not re.search(rf"^ARG {stem}_SHA256_AMD64=", text, flags=re.M):
            raise RuntimeError(f"ARG {stem}_SHA256_AMD64 not found")
        old = arg_value(text, f"{stem}_VERSION")
        text = set_arg(text, f"{stem}_VERSION", res["version"])
        text = set_arg(text, f"{stem}_SHA256_AMD64", res["sha_amd64"])
        text = set_arg(text, f"{stem}_SHA256_ARM64", res["sha_arm64"])
        return text, old, res["version"]

    if kind == "github-checksums":
        stem = stem_below(text, ann_line)
        old = arg_value(text, f"{stem}_VERSION")
        text = set_arg(text, f"{stem}_VERSION", res["version"])
        return text, old, res["version"]

    if kind == "aws-cli":
        old = arg_value(text, "AWS_CLI_VERSION")
        text = set_arg(text, "AWS_CLI_VERSION", res["version"])
        text = set_arg(text, "AWS_CLI_SHA256_AMD64", res["sha_amd64"])
        text = set_arg(text, "AWS_CLI_SHA256_ARM64", res["sha_arm64"])
        return text, old, res["version"]

    if kind == "pypi":
        # oci-cli -> OCI_CLI; any other package must have its own ARG
        # <PKG>_VERSION — never fall back to overwriting another tool's pins.
        stem = ann["package"].upper().replace("-", "_")
        if not re.search(rf"^ARG {stem}_VERSION=", text, flags=re.M):
            raise RuntimeError(f"ARG {stem}_VERSION not found (pypi package {ann['package']})")
        old = arg_value(text, f"{stem}_VERSION")
        text = set_arg(text, f"{stem}_VERSION", res["version"])
        text = set_arg(text, f"{stem}_WHEEL_SHA256", res["sha"])
        return text, old, res["version"]

    if kind == "nodejs":
        old = arg_value(text, "NODE_VERSION")
        text = set_arg(text, "NODE_VERSION", res["version"])
        text = set_arg(text, "NODE_SHA256_AMD64", res["sha_amd64"])
        text = set_arg(text, "NODE_SHA256_ARM64", res["sha_arm64"])
        return text, old, res["version"]

    if kind == "npm":
        stem = ann.get("arg") or ann["package"].upper().replace("-", "_")
        old = arg_value(text, f"{stem}_VERSION")
        text = set_arg(text, f"{stem}_VERSION", res["version"])
        return text, old, res["version"]

    raise RuntimeError(f"no apply logic for kind {kind}")


if __name__ == "__main__":
    sys.exit(main())
