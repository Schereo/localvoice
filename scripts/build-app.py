"""Offline LocalVoice staging and pre-signing verification (see build-app.sh --help)."""

import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path, PurePosixPath


ROOT = Path(__file__).resolve().parent.parent
SERVICE_ID = "com.localvoice.app"
# The bundle-relative paths of the helpers and data dictation uses.
LAUNCH_CONFIG = "engine=../Helpers/localvoice-engine\nmic=../Helpers/ctrlspeak-mic\n"
VAD_SHA256 = "e1122837f4154c511485fe0b9c64455f7b929c96fbb8d79fbdb336383ebd3720"
VAD_CONFIG = "vad=silero_vad.jit\n"
ENGINE_HELPER = "Contents/Helpers/localvoice-engine"
# MLX loads its kernels from mlx.metallib beside the executable (Qwen3-ASR).
MLX_METALLIB = "Contents/Helpers/mlx.metallib"
# Swift's Span back-deployment runtime; macOS 26 has it in /usr/lib/swift, macOS 15 does not.
SPAN_RUNTIME = "libswiftCompatibilitySpan.dylib"
ENGINE_NOTICES = ("FluidAudio-LICENSE", "speech-swift-LICENSE", "mlx-swift-LICENSE",
                  "whisper.cpp-LICENSE")
MANIFEST = "Contents/Resources/build-manifest.json"
RESOURCES = "Contents/Resources"
ENTRYPOINTS = (
    "Contents/MacOS/LocalVoice",
    "Contents/Helpers/ctrlspeak-mic",
    ENGINE_HELPER,
)
# The start and stop sounds (from ctrlSPEAK 1.8.0, MIT).
SOUNDS = ("on.wav", "off.wav")
LEGAL = ("LocalVoice-LICENSE", "LocalVoice-NOTICE.md", "ctrlSPEAK-LICENSE")
MACH_MAGICS = set(bytes.fromhex(x) for x in (
    "feedface", "cefaedfe", "feedfacf", "cffaedfe", "cafebabe", "bebafeca",
    "cafebabf", "bfbafeca",
))
DYLIB_LOADS = {
    "LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB",
    "LC_LOAD_UPWARD_DYLIB", "LC_LAZY_LOAD_DYLIB",
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def run(*args, capture=True, env=None):
    if args[0] == "xcrun":
        args = ("xcrun", "--no-cache", *args[1:])
    return subprocess.run(
        args, check=True, text=True,
        stdout=subprocess.PIPE if capture else None, env=env,
    ).stdout


def app_sources():
    """The Swift sources of the app executable, from src/app-sources.txt."""
    lines = (ROOT / "src/app-sources.txt").read_text().splitlines()
    return [ROOT / "src" / line.strip() for line in lines if line.strip() and not line.startswith("#")]


def install_app_icon(generator, work, resources):
    iconset = work / "LocalVoice.iconset"
    iconset.mkdir()
    run(str(generator), str(iconset), capture=False)
    run("iconutil", "-c", "icns", str(iconset), "-o", str(resources / "LocalVoice.icns"))


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def macos_version(value):
    require(re.fullmatch(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?", value),
            f"Invalid macOS version: {value}")
    return tuple(int(n) for n in (value + ".0").split(".")[:3])


def check_link(root, path):
    require(not Path(os.readlink(path)).is_absolute(), f"Absolute link: {path}")
    resolved = path.resolve(strict=True)
    require(resolved.is_relative_to(root) and not path.parent.is_relative_to(resolved),
            f"Escaping or recursive link: {path}")


def inventory(app):
    records = {}
    for directory, dirs, files in os.walk(app, followlinks=False):
        for name in sorted(dirs + files):
            path = Path(directory) / name
            relative = path.relative_to(app).as_posix()
            if relative == MANIFEST:
                continue
            if path.is_symlink():
                check_link(app, path)
                records[relative] = {"link": os.readlink(path)}
            elif path.is_file():
                records[relative] = {
                    "sha256": sha256(path),
                    "executable": bool(path.stat().st_mode & 0o111),
                }
            else:
                require(path.is_dir(), f"Unexpected file type: {path}")
    return records


def native_info(path):
    commands = run("xcrun", "otool", "-arch", "arm64", "-hv", "-l", str(path))
    header = re.search(r"^\s*MH_MAGIC_64\s+ARM64\s+\S+\s+\S+\s+(\S+)", commands, re.MULTILINE)
    require(header, f"Not an ARM64 Mach-O image: {path}")
    filetype = header[1]
    require(filetype in {"EXECUTE", "DYLIB", "BUNDLE"}, f"Unexpected Mach-O type {filetype}: {path}")
    loads, rpaths, versions = [], [], []
    for block in re.split(r"^Load command \d+\s*$", commands, flags=re.MULTILINE)[1:]:
        values = {}
        for line in block.splitlines():
            pair = line.strip().split(maxsplit=1)
            if len(pair) == 2:
                values[pair[0]] = pair[1]
        command = values.get("cmd")
        if command == "LC_BUILD_VERSION":
            platform = values.get("platform", "").lower()
            # A zippered library (Swift's Span runtime) also carries Mac Catalyst (6).
            if platform in {"6", "maccatalyst"}:
                continue
            require(platform in {"1", "macos"}, f"Not a macOS Mach-O image: {path}")
            versions.append(values["minos"])
        elif command == "LC_VERSION_MIN_MACOSX":
            versions.append(values["version"])
        elif command in DYLIB_LOADS or command == "LC_RPATH":
            value = values["path" if command == "LC_RPATH" else "name"]
            value = re.sub(r" \(offset \d+\)$", "", value)
            (rpaths if command == "LC_RPATH" else loads).append(value)
        elif command == "LC_DYLD_ENVIRONMENT":
            raise ValueError(f"Unsupported embedded dyld environment: {path}")
    require(len(versions) == 1, f"No unambiguous ARM64 macOS deployment target: {path}")
    return versions[0], loads, rpaths, filetype


def system_location(path):
    return path.startswith(("/usr/lib/", "/System/Library/")) and ".." not in PurePosixPath(path).parts


def verify_native(app, records, minimum):
    """Every Mach-O image is ARM64 for at most `minimum`, and every library an
    executable loads resolves inside the bundle or to the system."""
    images = {}
    arm64 = {}
    for name, record in records.items():
        if "sha256" not in record:
            continue
        path = app / name
        with path.open("rb") as stream:
            if stream.read(4) not in MACH_MAGICS:
                continue
        versions = run("xcrun", "lipo", "-archs", str(path)).split()
        require("arm64" in versions, f"Missing ARM64 slice: {name} ({' '.join(versions)})")
        target, loads, rpaths, filetype = native_info(path)
        require(macos_version(target) <= macos_version(minimum),
                f"{name} needs macOS {target}, above declared macOS {minimum}.")
        images[path] = (loads, rpaths, filetype)
        arm64[name] = target
        if name in ENTRYPOINTS[:2]:
            require(versions == ["arm64"] and macos_version(target) == macos_version(minimum),
                    f"{name} must target exactly arm64-apple-macosx{minimum}.")

    entrypoints = [name for name in ENTRYPOINTS if name in records]
    require(set(ENTRYPOINTS[:2]) <= set(entrypoints), "Missing the app or microphone executable.")
    resolved_entries = [(app / name).resolve() for name in entrypoints]
    for name, path in zip(entrypoints, resolved_entries):
        require(path in images and images[path][2] == "EXECUTE" and os.access(path, os.X_OK),
                f"Missing native executable: {name}")

    def expand(value, loader, executable):
        if value in ("@loader_path", "@executable_path"):
            value += "/."
        if value.startswith("@loader_path/"):
            path = loader.parent / value[len("@loader_path/"):]
        elif value.startswith("@executable_path/"):
            path = executable.parent / value[len("@executable_path/"):]
        else:
            require(system_location(value), f"Non-portable dyld path in {loader.name}: {value}")
            return value
        path = path.resolve()
        require(path.is_relative_to(app), f"Dyld path escapes app in {loader.name}: {value}")
        return str(path)

    visited = set()

    def resolve_image(loader, executable, inherited, stack=()):
        if loader in stack:  # cycles in dylib graphs are valid
            return
        loads, rpaths, _ = images[loader]
        search = tuple(dict.fromkeys([*(expand(p, loader, executable) for p in rpaths), *inherited]))
        key = (loader, executable, search)
        if key in visited:
            return
        visited.add(key)
        for load in loads:
            if load.startswith("@rpath/"):
                suffix = load[len("@rpath/"):]
                require(suffix and not Path(suffix).is_absolute() and ".." not in Path(suffix).parts,
                        f"Unsafe dyld dependency in {loader.name}: {load}")
                candidates = [f"{base}/{suffix}" for base in search]
            else:
                candidates = [expand(load, loader, executable)]
            for candidate in candidates:
                if system_location(candidate):
                    break  # macOS system libraries may be in the dyld shared cache
                dependency = Path(candidate).resolve()
                if dependency in images and images[dependency][2] == "DYLIB":
                    resolve_image(dependency, executable, search, stack + (loader,))
                    break
            else:
                raise ValueError(f"Unresolved dyld dependency in {loader.relative_to(app)}: {load}")

    for executable in resolved_entries:
        resolve_image(executable, executable, ())
    return arm64


def verify(app):
    app = app.resolve(strict=True)
    require(app.is_dir() and app.suffix == ".app", f"Expected an app bundle: {app}")
    manifest_path = app / MANIFEST
    require(manifest_path.is_file() and not manifest_path.is_symlink()
            and manifest_path.resolve() == manifest_path, "Missing or linked build manifest.")
    manifest = json.loads(manifest_path.read_text())
    require(manifest["schema"] == 2 and manifest["architecture"] == "arm64"
            and manifest["status"] == "staged-unverified-for-distribution",
            "Unexpected build manifest schema or status.")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    minimum = manifest["min_macos"]
    require(macos_version(minimum) >= (15, 0, 0), "Invalid minimum version in the build manifest.")
    require(info["LSMinimumSystemVersion"] == minimum
            and info["CFBundleIdentifier"] == SERVICE_ID
            and info["CFBundleExecutable"] == "LocalVoice"
            and info["CFBundleShortVersionString"] == manifest["localvoice_version"]
            and info["CFBundleVersion"] == manifest["localvoice_version"],
            "Bundle identity, version, or minimum macOS does not match the manifest.")
    vad = manifest["silero_vad"]
    expected_config = LAUNCH_CONFIG + (VAD_CONFIG if vad else "")
    require((app / RESOURCES / "launch.conf").read_text() == expected_config,
            "Expected the bundle-relative launcher configuration.")
    records = inventory(app)
    require(records == manifest["files"], "Bundle files, modes or hashes differ from the manifest.")
    for name in (*SOUNDS, *(f"Legal/{item}" for item in LEGAL), "LocalVoice.icns"):
        require(f"{RESOURCES}/{name}" in records, f"Missing staged asset: {name}")
    require(not any(name.endswith(".py") or "/python" in name for name in records),
            "The bundle must not contain Python.")
    vad_record = records.get(f"{RESOURCES}/silero_vad.jit")
    if vad:
        require(vad == VAD_SHA256 and vad_record and vad_record.get("sha256") == VAD_SHA256
                and f"{RESOURCES}/Legal/Silero-VAD-LICENSE" in records,
                "The optional Silero artifact or its legal material is invalid.")
    else:
        require(vad is None and vad_record is None, "Unexpected Silero artifact.")
    metallib = records.get(MLX_METALLIB, {})
    require(os.access(app / ENGINE_HELPER, os.X_OK)
            and all(f"{RESOURCES}/Legal/{name}" in records for name in ENGINE_NOTICES),
            "The engine requires its executable and the FluidAudio, speech-swift, mlx-swift and whisper.cpp licenses.")
    require(re.fullmatch(r"[0-9a-f]{64}", str(manifest.get("mlx_metallib")))
            and metallib.get("sha256") == manifest["mlx_metallib"],
            "The engine requires mlx.metallib beside it, as recorded in the manifest.")
    require(verify_native(app, records, minimum) == manifest["native_arm64_min_macos"],
            "Native deployment targets differ from the manifest.")
    return manifest


def stage(args):
    require(sys.platform == "darwin" and os.uname().machine == "arm64",
            "Staging requires native Apple Silicon macOS and the Apple CLT or Xcode.")
    minimum = args.min_macos
    require(macos_version(minimum) >= (15, 0, 0), "LocalVoice requires at least macOS 15.0.")
    engine = args.engine
    require(engine.is_file() and os.access(engine, os.X_OK), "The engine helper must be an executable file.")
    require(args.engine_license.is_file() and args.engine_license.stat().st_size,
            "A non-empty FluidAudio license is required.")
    require(args.mlx_metallib.is_file() and args.mlx_metallib.name == "mlx.metallib"
            and args.mlx_metallib.open("rb").read(4) == b"MTLB",
            "--mlx-metallib must be the mlx.metallib built by scripts/build-engine.sh.")
    require(args.engine_notices.is_dir()
            and all((args.engine_notices / name).is_file() and (args.engine_notices / name).stat().st_size
                    for name in ENGINE_NOTICES[1:]),
            "--engine-notices must hold the speech-swift, mlx-swift and whisper.cpp licenses.")
    resource_bundle = args.engine_resources
    if resource_bundle:
        require(resource_bundle.is_dir() and resource_bundle.name == "FluidAudio_FluidAudio.bundle",
                "Expected FluidAudio_FluidAudio.bundle from the engine build.")
    if args.vad_artifact:
        require(sha256(args.vad_artifact) == VAD_SHA256, "Silero VAD artifact SHA-256 mismatch.")
        require(args.vad_license.is_file() and args.vad_license.stat().st_size,
                "--vad-license must be a non-empty upstream license file.")
    build_root = ROOT / "build"
    output = (ROOT / args.output).resolve()
    require(build_root == build_root.resolve() and output.is_relative_to(build_root)
            and output.name == "LocalVoice.app",
            "--output must be named LocalVoice.app inside the repository's physical build/ directory.")
    require(not output.exists(), f"Output already exists: {output}")
    version = (ROOT / "VERSION").read_text().strip()
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version), "Invalid LocalVoice VERSION.")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".localvoice-", dir=output.parent) as temp:
        work = Path(temp)
        app = work / "LocalVoice.app"
        resources = app / RESOURCES
        notices = resources / "Legal"
        notices.mkdir(parents=True)
        (app / "Contents/MacOS").mkdir()
        (app / "Contents/Helpers").mkdir()
        for name in ("LICENSE", "NOTICE.md"):
            shutil.copy2(ROOT / name, notices / f"LocalVoice-{name}")
        shutil.copy2(ROOT / "assets/licenses/ctrlSPEAK-LICENSE", notices / "ctrlSPEAK-LICENSE")
        for name in SOUNDS:
            shutil.copy2(ROOT / "assets/sounds" / name, resources / name)
        config = LAUNCH_CONFIG
        if args.vad_artifact:
            shutil.copyfile(args.vad_artifact, resources / "silero_vad.jit")
            require(sha256(resources / "silero_vad.jit") == VAD_SHA256, "Silero VAD input changed.")
            shutil.copyfile(args.vad_license, notices / "Silero-VAD-LICENSE")
            config += VAD_CONFIG
        shutil.copyfile(engine, app / ENGINE_HELPER)
        (app / ENGINE_HELPER).chmod(0o755)
        shutil.copyfile(args.mlx_metallib, app / MLX_METALLIB)
        if f"@rpath/{SPAN_RUNTIME}" in run("xcrun", "otool", "-L", str(engine)):
            span = engine.parent / SPAN_RUNTIME
            require(span.is_file(), f"The engine loads {SPAN_RUNTIME}; put it beside the executable.")
            shutil.copyfile(span, (app / ENGINE_HELPER).parent / SPAN_RUNTIME)
        shutil.copyfile(args.engine_license, notices / "FluidAudio-LICENSE")
        for item in sorted(args.engine_notices.iterdir()):
            require(item.is_file() and not item.is_symlink() and item.name not in ENGINE_NOTICES[:1],
                    f"Unexpected engine notice: {item.name}")
            shutil.copyfile(item, notices / item.name)
        dependency_notices = args.engine_license.parent / "ThirdPartyLicenses"
        if dependency_notices.is_dir():
            shutil.copytree(dependency_notices, notices / "FluidAudio-ThirdPartyLicenses", symlinks=True)
        if resource_bundle:
            shutil.copytree(resource_bundle, (app / ENGINE_HELPER).parent / resource_bundle.name, symlinks=True)
        (resources / "launch.conf").write_text(config)

        sdk = run("xcrun", "--sdk", "macosx", "--show-sdk-path").strip()
        # Keep compiler caches under staging as well, rather than the user's install.
        compile_env = dict(os.environ, MACOSX_DEPLOYMENT_TARGET=minimum, TMPDIR=str(work),
                           CLANG_MODULE_CACHE_PATH=str(work / "module-cache"))

        def compile_swift(sources, binary, *flags):
            run("xcrun", "--sdk", "macosx", "swiftc", "-O", "-target", f"arm64-apple-macosx{minimum}",
                "-sdk", sdk, "-module-cache-path", str(work / "module-cache"), *flags,
                *(str(path) for path in sources), "-o", str(binary),
                capture=False, env=compile_env)

        # Without Sparkle on the search path the updater compiles to its stub: this app has none.
        compile_swift(app_sources(), app / ENTRYPOINTS[0], "-parse-as-library", "-D", "OVERLAY_EMBEDDED")
        compile_swift([ROOT / "src/ctrlspeak-mic.swift"], app / ENTRYPOINTS[1])
        icon_generator = work / "ctrlspeak-icon"
        compile_swift([ROOT / "src/ctrlspeak-icon.swift"], icon_generator)
        install_app_icon(icon_generator, work, resources)

        info = {
            "CFBundleDisplayName": "LocalVoice",
            "CFBundleExecutable": "LocalVoice",
            "CFBundleIconFile": "LocalVoice",
            "CFBundleIdentifier": SERVICE_ID,
            "CFBundleName": "LocalVoice",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": version,
            "LSMinimumSystemVersion": minimum,
            "LSUIElement": True,
            "NSHighResolutionCapable": True,
            "NSMicrophoneUsageDescription": "LocalVoice records audio to transcribe speech on this Mac.",
            "NSAppleEventsUsageDescription": "LocalVoice can pause media while you dictate.",
        }
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        records = inventory(app)
        manifest = {
            "schema": 2,
            "localvoice_version": version,
            "silero_vad": VAD_SHA256 if args.vad_artifact else None,
            "mlx_metallib": sha256(app / MLX_METALLIB),
            "architecture": "arm64",
            "min_macos": minimum,
            "build_sdk": run("xcrun", "--sdk", "macosx", "--show-sdk-version").strip(),
            "native_arm64_min_macos": verify_native(app, records, minimum),
            "status": "staged-unverified-for-distribution",
            "files": records,
        }
        (app / MANIFEST).write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
        # Reserve an empty destination before replacing it; never replace a
        # pre-existing bundle, even if another build ran during this one.
        output.mkdir()
        try:
            app.rename(output)
        except OSError:
            output.rmdir()
            raise
    print(f"Staged {output} (arm64, macOS {minimum}+).")
    print("Not signed for distribution, notarized, or runtime-tested.")


def main():
    parser = argparse.ArgumentParser(
        prog="build-app.sh",
        description="Stage an offline LocalVoice app, or verify a relocated pre-signing stage.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=f"""\
Inputs (not acquired by this script):
   --engine: localvoice-engine from scripts/build-engine.sh (macOS 15
             deployment target); a libswiftCompatibilitySpan.dylib it loads is
             taken from beside it. Also pass --mlx-metallib, the FluidAudio
             license as --engine-license, the other licenses as
             --engine-notices, and any FluidAudio_FluidAudio.bundle via
             --engine-resources. A ThirdPartyLicenses/ directory beside the
             license is copied.
   --vad-artifact: optional Silero VAD v6.2.1 silero_vad.jit
                   (SHA-256 {VAD_SHA256});
                   supply its upstream license with --vad-license.

  ./scripts/build-app.sh --engine build/engine/dist/localvoice-engine \\
      --mlx-metallib build/engine/dist/mlx.metallib \\
      --engine-license build/engine/dist/FluidAudio-LICENSE \\
      --engine-notices build/engine/dist/licenses --min-macos 15.0
  ./scripts/build-app.sh --verify 'build/LocalVoice.app'

--verify checks contents, links, ARM64 slices, deployment targets and linked
libraries without launching the app. It is not a signature check, release
attestation, functionality test, or test on the minimum macOS version.
Distribution signing and notarization are separate steps. Speech models aren't
bundled; they are installed by the model library.
""",
    )
    parser.add_argument("--vad-artifact", type=Path)
    parser.add_argument("--vad-license", type=Path)
    parser.add_argument("--engine", type=Path)
    parser.add_argument("--engine-license", type=Path)
    parser.add_argument("--engine-resources", type=Path)
    parser.add_argument("--mlx-metallib", type=Path)
    parser.add_argument("--engine-notices", type=Path)
    parser.add_argument("--min-macos", help="explicit deployment target, e.g. 15.0")
    parser.add_argument("--output", type=Path, help="default: build/LocalVoice.app (must not exist)")
    parser.add_argument("--verify", type=Path, metavar="APP")
    args = parser.parse_args()
    try:
        if args.verify is not None:
            if any((args.min_macos, args.output, args.vad_artifact, args.vad_license, args.engine,
                    args.engine_license, args.engine_resources, args.mlx_metallib, args.engine_notices)):
                parser.error("--verify cannot be combined with build options")
            manifest = verify(args.verify)
            print(f"Verified staging layout: {args.verify} (arm64, macOS {manifest['min_macos']}+).")
        else:
            if not all((args.engine, args.engine_license, args.mlx_metallib, args.engine_notices,
                        args.min_macos)):
                parser.error("building requires --engine, --engine-license, --mlx-metallib, "
                             "--engine-notices and --min-macos")
            if bool(args.vad_artifact) != bool(args.vad_license):
                parser.error("--vad-artifact and --vad-license must be supplied together")
            args.output = args.output or Path("build/LocalVoice.app")
            stage(args)
    except (ValueError, KeyError, TypeError, RuntimeError, OSError,
            subprocess.CalledProcessError) as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
