#!/usr/bin/env python3
"""Build-time, fail-closed native dependency bundler for Duvel."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys

ARCH = "arm64"
MINIMUM_MACOS = (15, 0, 0)
MPV_COMMIT = "b0841e8c4d156b8403dc1876c4cbd9011eb583f3"
SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/")
LOAD_DYLIB = re.compile(
    r"LC_(?:LOAD_DYLIB|LOAD_WEAK_DYLIB|REEXPORT_DYLIB|LOAD_UPWARD_DYLIB|LAZY_LOAD_DYLIB)$"
)
LICENSE_NAME = re.compile(r"^(copying|copyright|licen[cs]e|notice)([._-]|$)", re.I)


def run(*args: str) -> str:
    result = subprocess.run(args, check=True, text=True, stdout=subprocess.PIPE)
    return result.stdout


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def version_tuple(value: str) -> tuple[int, int, int]:
    pieces = value.split(".")
    return tuple(int(piece) for piece in (pieces + ["0", "0"])[:3])


class MachO:
    def __init__(self, path: Path):
        self.path = path
        text = run("otool", "-l", str(path))
        self.identifier: str | None = None
        self.dependencies: list[str] = []
        self.rpaths: list[str] = []
        self.deployments: list[tuple[int | None, tuple[int, int, int]]] = []
        command = None
        platform = None
        for raw_line in text.splitlines():
            line = raw_line.strip()
            if line.startswith("Load command "):
                command = None
                platform = None
            elif line.startswith("cmd "):
                command = line[4:]
            elif command == "LC_ID_DYLIB" and line.startswith("name "):
                self.identifier = line[5:].split(" (offset ", 1)[0]
            elif command and LOAD_DYLIB.fullmatch(command) and line.startswith("name "):
                self.dependencies.append(line[5:].split(" (offset ", 1)[0])
            elif command == "LC_RPATH" and line.startswith("path "):
                self.rpaths.append(line[5:].split(" (offset ", 1)[0])
            elif command == "LC_BUILD_VERSION":
                if line.startswith("platform "):
                    platform = int(line.split()[1])
                elif line.startswith("minos "):
                    self.deployments.append((platform, version_tuple(line.split()[1])))
            elif command == "LC_VERSION_MIN_MACOSX" and line.startswith("version "):
                self.deployments.append((1, version_tuple(line.split()[1])))

        if not self.deployments:
            raise RuntimeError(f"{path}: no macOS deployment target load command")

    def audit(self, bundled_names: set[str], executable: bool) -> None:
        architectures = run("lipo", "-archs", str(self.path)).split()
        if architectures != [ARCH]:
            raise RuntimeError(f"{self.path}: expected only {ARCH}, got {architectures}")
        for platform, minimum in self.deployments:
            if platform != 1:
                raise RuntimeError(f"{self.path}: non-macOS build platform {platform}")
            if minimum > MINIMUM_MACOS:
                raise RuntimeError(f"{self.path}: deployment target {minimum} exceeds 15.0")

        expected_rpath = (
            "@executable_path/../Frameworks" if executable else "@loader_path"
        )
        if self.rpaths != [expected_rpath]:
            raise RuntimeError(
                f"{self.path}: unsafe rpaths {self.rpaths}; expected only {expected_rpath}"
            )
        if not executable and self.identifier != f"@rpath/{self.path.name}":
            raise RuntimeError(f"{self.path}: unsafe install name {self.identifier}")

        for dependency in self.dependencies:
            if dependency.startswith(SYSTEM_PREFIXES):
                continue
            if dependency.startswith("/"):
                raise RuntimeError(f"{self.path}: absolute dependency {dependency}")
            name = dependency.removeprefix("@rpath/")
            if dependency != f"@rpath/{name}" or name not in bundled_names:
                raise RuntimeError(f"{self.path}: unresolved dependency {dependency}")


def find_brew() -> str:
    brew = shutil.which("brew")
    for candidate in (brew, "/opt/homebrew/bin/brew", "/usr/local/bin/brew"):
        if candidate and Path(candidate).is_file():
            return candidate
    raise RuntimeError("Homebrew is required at build time to locate pinned Vulkan artifacts")


def brew_formula_prefix(brew: str, formula: str) -> Path:
    return Path(run(brew, "--prefix", formula).strip()).resolve(strict=True)


def cellar_details(path: Path) -> tuple[str, str, Path] | None:
    parts = path.parts
    try:
        index = parts.index("Cellar")
        formula, version = parts[index + 1], parts[index + 2]
    except (ValueError, IndexError):
        return None
    return formula, version, Path(*parts[: index + 3])


def main() -> None:
    if len(sys.argv) != 3:
        raise RuntimeError("expected Duvel.app and libmpv.dylib arguments")
    for tool in ("otool", "lipo", "install_name_tool", "codesign"):
        if not shutil.which(tool):
            raise RuntimeError(f"required build tool not found: {tool}")

    app = Path(sys.argv[1]).resolve(strict=True)
    libmpv_source = Path(sys.argv[2]).resolve(strict=True)
    contents = app / "Contents"
    executable = contents / "MacOS" / "Duvel"
    frameworks = contents / "Frameworks"
    resources = contents / "Resources"
    if not executable.is_file():
        raise RuntimeError(f"missing Swift executable: {executable}")

    for path in (frameworks, resources / "vulkan", resources / "Licenses"):
        if path.exists():
            shutil.rmtree(path)
    for path in (frameworks, resources / "vulkan" / "icd.d", resources / "Licenses"):
        path.mkdir(parents=True, exist_ok=True)
    inventory_path = resources / "BundleInventory.json"
    inventory_path.unlink(missing_ok=True)

    brew = find_brew()
    loader_prefix = brew_formula_prefix(brew, "vulkan-loader")
    moltenvk_prefix = brew_formula_prefix(brew, "molten-vk")
    loader_source = (loader_prefix / "lib" / "libvulkan.1.dylib").resolve(strict=True)
    moltenvk_source = (moltenvk_prefix / "lib" / "libMoltenVK.dylib").resolve(strict=True)
    icd_source = (moltenvk_prefix / "etc" / "vulkan" / "icd.d" / "MoltenVK_icd.json").resolve(
        strict=True
    )

    # Real source paths identity-map aliases and symlinks to one bundled filename.
    items: dict[Path, Path] = {}
    names: dict[str, Path] = {}
    original_info: dict[Path, MachO] = {}

    def register(source: Path, preferred_name: str | None = None) -> Path:
        source = source.resolve(strict=True)
        if source in items:
            return items[source]
        name = preferred_name or source.name
        if not name or name in (".", "..") or "/" in name:
            raise RuntimeError(f"invalid bundled dylib name: {name}")
        if name in names and source != names[name]:
            raise RuntimeError(f"dependency filename collision: {name}")
        destination = frameworks / name
        shutil.copyfile(source, destination)
        destination.chmod(destination.stat().st_mode | stat.S_IWUSR)
        items[source] = destination
        names[name] = source
        original_info[source] = MachO(source)
        return destination

    register(libmpv_source, "libmpv.dylib")
    register(loader_source, "libvulkan.1.dylib")
    register(moltenvk_source, "libMoltenVK.dylib")
    executable_info = MachO(executable)

    def resolve(dependency: str, source: Path, info: MachO) -> Path | None:
        if dependency.startswith(SYSTEM_PREFIXES):
            return None
        if dependency.startswith("/"):
            return Path(dependency)
        if dependency.startswith("@loader_path/"):
            suffix = dependency.removeprefix("@loader_path/")
            return source.parent / suffix
        if dependency.startswith("@executable_path/"):
            suffix = dependency.removeprefix("@executable_path/")
            return executable.parent / suffix
        if dependency.startswith("@rpath/"):
            name = dependency.removeprefix("@rpath/")
            if "/" in name:
                raise RuntimeError(f"{source}: nested @rpath dependency is unsupported: {dependency}")
            # Explicitly registered libmpv/Vulkan aliases take precedence over build rpaths.
            if name in names:
                return names[name]
            for rpath in info.rpaths:
                if rpath.startswith("@loader_path"):
                    base = source.parent / rpath.removeprefix("@loader_path").lstrip("/")
                elif rpath.startswith("@executable_path"):
                    base = executable.parent / rpath.removeprefix("@executable_path").lstrip("/")
                elif rpath.startswith("/"):
                    base = Path(rpath)
                else:
                    continue
                candidate = base / name
                if candidate.is_file():
                    return candidate
            raise RuntimeError(f"{source}: cannot resolve {dependency} from {info.rpaths}")
        raise RuntimeError(f"{source}: unsafe relative dependency {dependency}")

    # Walk both the executable and every copied original until the closure stops growing.
    processed: set[Path] = set()
    while True:
        pending = [(executable, executable_info)] + [
            (source, original_info[source])
            for source in items
            if source not in processed
        ]
        pending = [(source, info) for source, info in pending if source not in processed]
        if not pending:
            break
        for source, info in pending:
            processed.add(source)
            for dependency in info.dependencies:
                dependency_source = resolve(dependency, source, info)
                if dependency_source is not None:
                    register(dependency_source)

    def rewrite(path: Path, info: MachO, source: Path) -> None:
        commands = ["install_name_tool"]
        if path != executable:
            commands.extend(("-id", f"@rpath/{path.name}"))
        target = "@executable_path/../Frameworks" if path == executable else "@loader_path"
        for rpath in dict.fromkeys(info.rpaths):
            if rpath != target:
                commands.extend(("-delete_rpath", rpath))
        for dependency in info.dependencies:
            dependency_source = resolve(dependency, source, info)
            if dependency_source is not None:
                destination = items[dependency_source.resolve(strict=True)]
                commands.extend(("-change", dependency, f"@rpath/{destination.name}"))
        if target not in info.rpaths:
            commands.extend(("-add_rpath", target))
        if len(commands) > 1:
            subprocess.run([*commands, str(path)], check=True)

    rewrite(executable, executable_info, executable)
    for source, destination in items.items():
        rewrite(destination, original_info[source], source)

    manifest = json.loads(icd_source.read_text())
    manifest["ICD"]["library_path"] = "../../../Frameworks/libMoltenVK.dylib"
    icd_destination = resources / "vulkan" / "icd.d" / "MoltenVK_icd.json"
    icd_destination.write_text(json.dumps(manifest, indent=2) + "\n")

    bundled_names = set(names)
    executable_info = MachO(executable)
    executable_info.audit(bundled_names, executable=True)
    for destination in items.values():
        MachO(destination).audit(bundled_names, executable=False)

    # Nested code is signed before resources are sealed by the application signature.
    for destination in sorted(items.values(), key=lambda path: len(path.parts), reverse=True):
        subprocess.run(
            ("codesign", "--force", "--sign", "-", "--timestamp=none", str(destination)),
            check=True,
        )

    formula_roots: dict[str, tuple[str, Path]] = {}
    for source in items:
        details = cellar_details(source)
        if details:
            formula, version, root = details
            previous = formula_roots.get(formula)
            if previous and previous[0] != version:
                raise RuntimeError(f"multiple pinned versions of {formula}: {previous[0]}, {version}")
            formula_roots[formula] = (version, root)

    # Pin the actual native closure, including indirect codecs, not brew's current catalog.
    lock_path = Path(__file__).resolve().parents[1] / "NativeLibraries.lock"
    closure = {
        destination.name: {
            "package": cellar_details(source)[0],
            "version": cellar_details(source)[1],
            "sha256": sha256(source),
        }
        for source, destination in items.items() if cellar_details(source)
    }
    if os.environ.get("DUVEL_UPDATE_NATIVE_LOCK") == "1":
        lock_path.write_text(json.dumps(closure, indent=2, sort_keys=True) + "\n")
    elif closure != json.loads(lock_path.read_text()):
        raise RuntimeError("Native libraries differ from Vendor/NativeLibraries.lock; review before rebuilding with DUVEL_UPDATE_NATIVE_LOCK=1")

    formula_metadata: dict[str, dict] = {}
    if formula_roots:
        metadata = json.loads(run(brew, "info", "--json=v2", *sorted(formula_roots)))
        formula_metadata = {formula["name"]: formula for formula in metadata["formulae"]}
    license_root = resources / "Licenses"
    for formula, (_, root) in formula_roots.items():
        destinations = {root}
        destinations.add(root / "share" / "doc" / formula)
        for directory in destinations:
            if not directory.is_dir():
                continue
            for license_file in directory.iterdir():
                if license_file.is_file() and LICENSE_NAME.match(license_file.name):
                    target = license_root / formula / license_file.name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(license_file, target)

    mpv_root = Path(__file__).resolve().parents[2] / ".build" / "mpv"
    mpv_copyright = mpv_root / "Copyright"
    if not mpv_copyright.is_file():
        raise RuntimeError(f"missing mpv license inventory source: {mpv_copyright}")
    (license_root / "mpv").mkdir(parents=True, exist_ok=True)
    shutil.copyfile(mpv_copyright, license_root / "mpv" / "Copyright")
    for notice in ("LICENSE.GPL", "LICENSE.LGPL"):
        shutil.copyfile(mpv_root / notice, license_root / "mpv" / notice)

    packages: dict[str, dict] = {
        "mpv": {
            "version": "0.42.0",
            "commit": MPV_COMMIT,
            "license": "GPL-2.0-or-later",
        }
    }
    for formula, (version, _) in formula_roots.items():
        details = formula_metadata.get(formula, {})
        packages[formula] = {
            "version": version,
            "license": details.get("license"),
            "revision": details.get("revision", 0),
        }

    files = []
    for source, destination in sorted(items.items(), key=lambda item: str(item[1])):
        details = cellar_details(source)
        if details:
            package = details[0]
        elif source == libmpv_source:
            package = "mpv"
        else:
            raise RuntimeError(f"no pinned package provenance for {source}")
        files.append(
            {
                "path": str(destination.relative_to(app)),
                "sha256": sha256(destination),
                "package": package,
            }
        )
    files.append(
        {
            "path": str(icd_destination.relative_to(app)),
            "sha256": sha256(icd_destination),
            "package": "molten-vk",
        }
    )
    inventory = {
        "architecture": ARCH,
        "minimum_macos": "15.0",
        "packages": packages,
        "files": files,
        "vulkan_driver_manifest": str(icd_destination.relative_to(app)),
    }
    inventory_path.write_text(json.dumps(inventory, indent=2, sort_keys=True) + "\n")

    subprocess.run(
        (
            "codesign",
            "--force",
            "--sign",
            "-",
            "--timestamp=none",
            str(app),
        ),
        check=True,
    )
    subprocess.run(("codesign", "--verify", "--strict", "--verbose=2", str(app)), check=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        print(f"bundle: error: {error}", file=sys.stderr)
        sys.exit(1)
