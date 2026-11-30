#!/usr/bin/env python3
"""Build an ad-hoc-signed test app (portable: it runs on any Apple Silicon Mac
with macOS 15, and is what CI publishes as a dev release).

Every build embeds Sparkle.framework (scripts/fetch-sparkle.sh). Only with
--feed-url does the app get an update feed and the key that update archives
must be signed with; without it the updater stays off. Builds under any
identity but the release one (com.localvoice.app, as build.yml builds tags) are
dev builds: they honour LOCALVOICE_DATA_DIR and LOCALVOICE_MODELS_DIR, so they
run beside the installed app, and LOCALVOICE_TEST_WAV
(src/localvoice-dev-seam.swift). A release-identity build has none of them."""

import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import subprocess
import tempfile
from urllib.request import urlopen


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("build_app", ROOT / "scripts/build-app.py")
staging = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(staging)


# Public half of the EdDSA key that signs update archives and delta patches (see
# docs/setup.md, "In-app updates"). The private half is the SPARKLE_ED_PRIVATE_KEY
# secret of the `release` environment. Changing it strands every installed copy:
# they would refuse all later updates.
SPARKLE_PUBLIC_KEY = "BWe3PVy/ap6CRQquFjr+TiR8+1UXLHb5gxoBpvyPBnM="
# Parts of Sparkle.framework a non-sandboxed app never uses at run time.
SPARKLE_UNUSED = ("XPCServices", "Headers", "PrivateHeaders", "Modules")
# Silero VAD v6.2.1, as pinned for the weights (staging.VAD_SHA256): its license text
# ships beside them, on this path as on build-app.py's.
VAD_SOURCE = "https://raw.githubusercontent.com/snakers4/silero-vad/v6.2.1"
VAD_LICENSE_SHA256 = "2e63e9a38b6e8fc0c7bc37ce174caca1862870856c6daf5697cfb785e925520b"
# The identity of tagged releases (build.yml's release channel). Only other identities,
# such as the dev pre-releases' com.localvoice.dev, get the dev-only overrides.
RELEASE_IDENTIFIER = staging.SERVICE_ID


def swift_flags(bundle_identifier):
    """Compiler flags for the app executable. LOCALVOICE_DEV_BUILD turns on what a dev
    build honours (LOCALVOICE_DATA_DIR, LOCALVOICE_MODELS_DIR, LOCALVOICE_TEST_WAV);
    a build under the release identity never gets it."""
    flags = ["-parse-as-library", "-D", "OVERLAY_EMBEDDED"]
    if bundle_identifier != RELEASE_IDENTIFIER:
        flags += ["-D", "LOCALVOICE_DEV_BUILD"]
    return flags


def fetch_checked(url, path, digest, limit):
    if path.is_file() and staging.sha256(path) == digest:
        return path
    with urlopen(url, timeout=30) as response:
        data = response.read(limit + 1)
    staging.require(len(data) <= limit and hashlib.sha256(data).hexdigest() == digest,
                    f"Pinned asset verification failed: {path.name}")
    path.write_bytes(data)
    return path


def sparkle_path():
    output = subprocess.check_output([str(ROOT / "scripts/fetch-sparkle.sh")], text=True)
    line = next(line for line in output.splitlines() if line.startswith("Sparkle: "))
    return Path(line[len("Sparkle: "):])


def embed_sparkle(source, frameworks):
    """Copy Sparkle.framework into the bundle without its build-time and sandbox-only parts."""
    frameworks.mkdir(parents=True, exist_ok=True)
    framework = frameworks / "Sparkle.framework"
    # ditto keeps the framework's symlinks (Versions/Current and the links into it).
    subprocess.run(["/usr/bin/ditto", str(source / "Sparkle.framework"), str(framework)], check=True)
    for name in SPARKLE_UNUSED:
        link = framework / name
        if link.is_symlink():
            link.unlink()
        for version in (framework / "Versions").iterdir():
            if not version.is_symlink() and (version / name).exists():
                shutil.rmtree(version / name)
    return framework


def update_keys(feed_url):
    """The Info.plist keys that turn the updater on, or none."""
    if not feed_url:
        return {}
    return {
        "SUFeedURL": feed_url,
        "SUPublicEDKey": SPARKLE_PUBLIC_KEY,
        # Look for an update once a day without asking first (Settings › General ›
        # Updates turns it off), and never send a system profile.
        "SUEnableAutomaticChecks": True,
        "SUEnableSystemProfiling": False,
    }


# The environment variables only a dev build reads.
DEV_OVERRIDES = ("LOCALVOICE_DATA_DIR", "LOCALVOICE_MODELS_DIR", "LOCALVOICE_TEST_WAV",
                 "LOCALVOICE_TEST_RESULT", "LOCALVOICE_TEST_QUIT")


def dev_overrides(executable):
    """The dev-only variables named in a built executable."""
    data = Path(executable).read_bytes()
    return [name for name in DEV_OVERRIDES if name.encode() in data]


def engine_path(option):
    """localvoice-engine in the layout scripts/build-engine.sh stages (its dist/ folder)."""
    if option:
        return option.resolve(strict=True)
    output = subprocess.check_output([str(ROOT / "scripts/build-engine.sh")], text=True)
    line = next(line for line in output.splitlines() if line.startswith("Engine: "))
    return Path(line[len("Engine: "):])


def fetch_vad(destination):
    """The pinned Silero VAD weights and their license text, downloaded once."""
    destination.mkdir(parents=True, exist_ok=True)
    weights = fetch_checked(f"{VAD_SOURCE}/src/silero_vad/data/silero_vad.jit",
                            destination / "silero_vad.jit", staging.VAD_SHA256, 2_272_526)
    license_text = fetch_checked(f"{VAD_SOURCE}/LICENSE", destination / "Silero-VAD-LICENSE",
                                 VAD_LICENSE_SHA256, 16_384)
    return weights, license_text


def linked_libraries(executable):
    return subprocess.check_output(["/usr/bin/otool", "-L", str(executable)], text=True)


def embed_engine(engine, helpers, legal, links=None):
    """The helper, the MLX kernels it loads from beside it, and the licenses of what it links.
    `links`: the helper's `otool -L` output (the tests pass one)."""
    dist = engine.parent
    metallib = dist / "mlx.metallib"
    notices = dist / "licenses"
    license_file = dist / "FluidAudio-LICENSE"
    staging.require(metallib.is_file() and notices.is_dir() and license_file.is_file(),
                    f"Expected mlx.metallib, licenses/ and FluidAudio-LICENSE beside {engine}.")
    span = dist / staging.SPAN_RUNTIME
    # A helper that loads the Span runtime cannot start on macOS 15 without it; a newer
    # system has its own copy, so the build machine would not notice it missing.
    if f"@rpath/{staging.SPAN_RUNTIME}" in (linked_libraries(engine) if links is None else links):
        staging.require(span.is_file(), f"The engine loads {staging.SPAN_RUNTIME}; it must be beside {engine} "
                                        "(scripts/build-engine.sh stages it).")
    shutil.copy2(engine, helpers / "localvoice-engine")
    shutil.copy2(metallib, helpers / "mlx.metallib")
    if span.is_file():
        shutil.copy2(span, helpers / staging.SPAN_RUNTIME)
    shutil.copy2(license_file, legal / "FluidAudio-LICENSE")
    if (dist / "ThirdPartyLicenses").is_dir():
        shutil.copytree(dist / "ThirdPartyLicenses", legal / "FluidAudio-ThirdPartyLicenses")
    for item in sorted(notices.iterdir()):
        shutil.copy2(item, legal / item.name)


def version_key(version):
    return tuple(int(part) for part in version.split("."))


def native_problems(name, info, beside, minimum="15.0"):
    """What keeps a bundled executable from starting on macOS `minimum`: `info` is
    build-app.py's native_info() of it, `beside` the names of the files in its folder."""
    version, loads, rpaths, _ = info
    problems = []
    if version_key(version) > version_key(minimum):
        problems.append(f"{name} needs macOS {version}, the app promises {minimum}.")
    for load in loads:
        if load.startswith("@rpath/"):
            library = load[len("@rpath/"):]
            # Sparkle is found through the app executable's own rpath, in Frameworks.
            if library.startswith("Sparkle.framework/"):
                continue
            if "@loader_path" not in rpaths or library not in beside:
                problems.append(f"{name} loads {library}, which is not bundled beside it.")
        elif not staging.system_location(load):
            problems.append(f"{name} loads {load}, which is neither bundled nor part of macOS.")
    return problems


def check_natives(bundle):
    """Every executable the app starts, and what it loads from the bundle, runs on
    macOS 15 as packaged: deployment targets, and libraries that resolve inside the
    bundle or the system. Then the engine helper is started once from its place in the
    bundle: without arguments it answers with a usage error, which it can only do if
    the dynamic linker found everything."""
    helpers = bundle / "Contents/Helpers"
    beside = {path.name for path in helpers.iterdir()}
    problems = []
    for path in (bundle / "Contents/MacOS/LocalVoice", helpers / "ctrlspeak-mic", helpers / "localvoice-engine",
                 helpers / staging.SPAN_RUNTIME):
        if path.exists():
            problems += native_problems(path.name, staging.native_info(path), beside if path.parent == helpers else set())
    staging.require(not problems, " ".join(problems))
    result = subprocess.run([str(helpers / "localvoice-engine")], capture_output=True, timeout=120)
    staging.require(helper_started(result.returncode, result.stdout),
                    f"The bundled engine helper does not start (status {result.returncode}).")


def helper_started(status, output):
    """Whether the helper, run without arguments, got as far as its own usage error."""
    try:
        reply = json.loads(output.decode().splitlines()[0])
    except (IndexError, ValueError, UnicodeDecodeError):
        return False
    return status == 1 and reply.get("event") == "error" and "Usage:" in reply.get("error", "")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", type=Path,
                        help="reuse localvoice-engine from build-engine.sh's dist/ folder")
    parser.add_argument("--output", default="LocalVoice.app", help="app bundle name inside build/dev")
    parser.add_argument("--bundle-identifier", default="com.localvoice.dev")
    parser.add_argument("--display-name", default="LocalVoice Test")
    parser.add_argument("--version", default="1.0", help="CFBundleShortVersionString")
    parser.add_argument("--build-number", default="1", help="CFBundleVersion")
    parser.add_argument("--feed-url", help="Sparkle appcast URL; turns on in-app updates")
    parser.add_argument("--sign", default="-", metavar="IDENTITY",
                        help="codesign identity; '-' signs ad hoc. A stable identity such as "
                             "'Apple Development: …' keeps macOS permissions across rebuilds")
    parser.add_argument("--fetch-vad", action="store_true",
                        help="only download the pinned Silero VAD weights into build/dev (for check.sh's "
                             "vector test) and exit")
    args = parser.parse_args()
    if args.fetch_vad:
        print(f"Silero VAD: {fetch_vad(ROOT / 'build/dev')[0]}")
        return
    if os.uname().sysname != "Darwin" or os.uname().machine != "arm64":
        parser.error("Apple Silicon macOS is required.")
    for value in (args.version, args.build_number):
        if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", value):
            parser.error(f"Expected a dotted numeric version, got {value!r}.")
    if not re.fullmatch(r"(?:[A-Za-z0-9-]+\.)+[A-Za-z0-9-]+", args.bundle_identifier):
        parser.error("Expected a reverse-DNS bundle identifier.")
    if args.feed_url and not args.feed_url.startswith("https://"):
        parser.error("--feed-url must be an https:// URL.")

    destination = ROOT / "build/dev"
    output = Path(args.output)
    staging.require(output.name == args.output and output.suffix == ".app",
                    "--output must be an .app filename inside build/dev.")
    app = destination / output
    staging.require(destination.resolve() == destination, "Expected a physical build/dev directory.")
    staging.require(not app.exists(), f"App already exists: {app}; move it out of the build directory before rebuilding.")
    vad, vad_license = fetch_vad(destination)
    engine = engine_path(args.engine)
    staging.require(os.access(engine, os.X_OK), "The engine helper is missing or not executable.")
    sparkle = sparkle_path()

    with tempfile.TemporaryDirectory(prefix=".staging-", dir=destination) as temporary:
        scratch = Path(temporary)
        bundle = scratch / "LocalVoice.app"
        resources = bundle / "Contents/Resources"
        helpers = bundle / "Contents/Helpers"
        macos = bundle / "Contents/MacOS"
        legal = resources / "Legal"
        for folder in (legal, helpers, macos):
            folder.mkdir(parents=True)
        shutil.copy2(vad, resources / "silero_vad.jit")
        # The weights are MIT: their copyright and permission notice ships with them.
        shutil.copy2(vad_license, legal / "Silero-VAD-LICENSE")
        for name in staging.SOUNDS:
            shutil.copy2(ROOT / "assets/sounds" / name, resources / name)
        for name in ("LICENSE", "NOTICE.md"):
            shutil.copy2(ROOT / name, legal / f"LocalVoice-{name}")
        shutil.copy2(ROOT / "assets/licenses/ctrlSPEAK-LICENSE", legal / "ctrlSPEAK-LICENSE")
        embed_engine(engine, helpers, legal)

        swift = ["xcrun", "swiftc", "-O", "-target", "arm64-apple-macosx15.0",
                 "-module-cache-path", str(scratch / "module-cache")]
        embed_sparkle(sparkle, bundle / "Contents/Frameworks")
        subprocess.run([*swift, *swift_flags(args.bundle_identifier), "-F", str(sparkle), "-framework", "Sparkle",
                        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                        *(str(path) for path in staging.app_sources()),
                        "-o", str(macos / "LocalVoice")], check=True)
        # The updater code compiles to a stub when Sparkle cannot be imported; refuse that build.
        staging.require("@rpath/Sparkle.framework/" in linked_libraries(macos / "LocalVoice"),
                        "The launcher does not link Sparkle.")
        if args.bundle_identifier == RELEASE_IDENTIFIER:
            staging.require(not dev_overrides(macos / "LocalVoice"),
                            "A release build must not contain the dev-only overrides.")
        subprocess.run([*swift, str(ROOT / "src/ctrlspeak-mic.swift"),
                        "-o", str(helpers / "ctrlspeak-mic")], check=True)
        icon_generator = scratch / "ctrlspeak-icon"
        subprocess.run([*swift, str(ROOT / "src/ctrlspeak-icon.swift"),
                        "-o", str(icon_generator)], check=True)
        staging.install_app_icon(icon_generator, scratch, resources)
        (resources / "launch.conf").write_text(staging.LAUNCH_CONFIG + staging.VAD_CONFIG)
        (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": args.bundle_identifier,
            "CFBundleExecutable": "LocalVoice",
            "CFBundleIconFile": "LocalVoice",
            "CFBundleName": args.display_name,
            "CFBundleDisplayName": args.display_name,
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": args.build_number,
            "CFBundleShortVersionString": args.version,
            "LSMinimumSystemVersion": "15.0",
            "LSUIElement": True,
            "NSMicrophoneUsageDescription": "LocalVoice records audio for on-device dictation.",
            "NSAppleEventsUsageDescription": "LocalVoice can pause media when dictation starts.",
            **update_keys(args.feed_url),
        }))
        subprocess.run(["/usr/bin/codesign", "--force", "--deep", "--sign", args.sign, str(bundle)], check=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(bundle)], check=True)
        staging.require((legal / "Silero-VAD-LICENSE").is_file() and (resources / "silero_vad.jit").is_file(),
                        "The Silero VAD weights and their license belong in the bundle together.")
        check_natives(bundle)
        bundle.rename(app)

    print(f"Test app: {app}")
    print(f"Open with: open {shlex.quote(str(app))}")


if __name__ == "__main__":
    main()
