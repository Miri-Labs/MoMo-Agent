# /// script
# requires-python = ">=3.12"
# ///
"""Prepare pinned sherpa Apple libraries before SwiftPM resolves local binary targets."""
import argparse
import fcntl
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def inventory(directory):
    if not directory.is_dir() or directory.is_symlink():
        return {}
    actual = {}
    for path in sorted(directory.rglob("*")):
        name = str(path.relative_to(directory))
        if path.is_symlink():
            actual[name] = {"link": str(path.readlink())}
        elif path.is_file():
            actual[name] = {"sha256": digest(path)}
    return actual


def prepare(scratch, output):
    manifest = json.loads((ROOT / "runtime-manifest.json").read_text())
    scratch.mkdir(parents=True, exist_ok=True)
    output.mkdir(parents=True, exist_ok=True)
    with (output / ".prepare.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        prepare_locked(scratch, output, manifest["platforms"])


def prepare_locked(scratch, output, platforms):
    builder = ROOT / "build-coreml-runtime.py"
    provenance = json.loads((ROOT / "runtime-build-provenance.json").read_text())
    revision = provenance[0]["source"]
    inputs = {"builder": digest(builder), "manifest": digest(ROOT / "runtime-manifest.json"), "source": revision}
    receipt = output / ".local-runtime.json"
    cached = json.loads(receipt.read_text()) if receipt.is_file() else {}
    local = cached.get("files", {}) if cached.get("inputs") == inputs else {}
    for platform, artifact in platforms.items():
        files = inventory(output / f"{platform}.xcframework")
        if files != artifact["files"] and files != local.get(platform):
            break
    else:
        print("Verified existing iOS and macOS speech runtimes")
        return

    with tempfile.TemporaryDirectory(prefix="sherpa-runtime-", dir=scratch) as temp:
        temp = Path(temp)
        source = temp / "source"
        subprocess.run(["git", "init", "--quiet", str(source)], check=True)
        subprocess.run(["git", "-C", str(source), "fetch", "--quiet", "--depth=1",
                        "https://github.com/k2-fsa/sherpa-onnx.git", revision], check=True)
        subprocess.run(["git", "-C", str(source), "checkout", "--quiet", "--detach", "FETCH_HEAD"], check=True)
        # Stage on the output volume so installing a verified framework is a rename.
        with tempfile.TemporaryDirectory(prefix=".sherpa-install-", dir=output) as install:
            staged = Path(install)
            subprocess.run([sys.executable, str(builder), "--source", str(source),
                            "--scratch", str(temp / "build"), "--output", str(staged)], check=True)
            built = {}
            for platform, artifact in platforms.items():
                files = inventory(staged / f"{platform}.xcframework")
                # Compilers can produce different archive bytes. Headers, plist files,
                # symlinks and the complete list of paths must match the known build.
                if files.keys() != artifact["files"].keys() or any(
                    value != files[name] for name, value in artifact["files"].items()
                    if not name.endswith("/SherpaOnnxC")
                ):
                    raise ValueError(f"Unexpected {platform} speech framework contents")
                built[platform] = files
            for platform in platforms:
                target = output / f"{platform}.xcframework"
                previous = staged / f"previous-{platform}"
                if target.exists() or target.is_symlink():
                    target.rename(previous)
                try:
                    (staged / target.name).rename(target)
                except OSError:
                    if previous.exists() or previous.is_symlink():
                        previous.rename(target)
                    raise
            record = staged / "receipt.json"
            record.write_text(json.dumps({"inputs": inputs, "files": built}))
            record.replace(receipt)
    print("Prepared iOS and macOS speech runtimes from verified public sources")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scratch-directory", type=Path, required=True)
    parser.add_argument("--output", type=Path, default=ROOT.parents[1] / "Vendor/SherpaOnnx/Binaries")
    args = parser.parse_args()
    prepare(args.scratch_directory.resolve(), args.output.resolve())
