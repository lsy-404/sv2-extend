"""Build one native Extend plugin from one or more platform build directories."""
import argparse
import json
from pathlib import Path, PurePosixPath
import re
from zipfile import ZipFile, ZIP_STORED


def package(sources, out, notices=(), resources=None, name_override=None):
    manifest = None
    platforms = {}
    files = {}
    for folder in sources:
        plugin = json.loads((folder / "plugin.json").read_text(encoding="utf-8"))
        libraries = plugin.pop("nativeLibraries")
        helpers = plugin.pop("nativeHelpers", {})
        guards = plugin.pop("startupGuard", {})
        if manifest is None:
            manifest = plugin
        if (plugin != manifest or plugin.get("schema") != 1 or
                not re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]{0,95}", plugin["id"]) or
                not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", plugin["version"]) or
                not libraries or set(helpers) - libraries.keys() or set(guards) - libraries.keys()):
            raise ValueError(f"Inconsistent plugin manifest in {folder}")
        for key, items in (("nativeLibraries", libraries), ("nativeHelpers", helpers), ("startupGuard", guards)):
            if items:
                entries = platforms.setdefault(key, {})
                if entries.keys() & items.keys():
                    raise ValueError(f"Duplicate platform in {folder}")
                entries.update(items)
        paths = set(libraries.values())
        for binaries in helpers.values():
            paths.update(binaries)
        for name in paths:
            relative = PurePosixPath(name)
            file = folder / relative
            if (relative.is_absolute() or ".." in relative.parts or "\\" in name or
                    relative.as_posix() != name or ":" in name or file.resolve() != file.absolute()
                    or not file.is_file() or name in files or name == "plugin.json"):
                raise ValueError(f"Invalid or duplicate binary: {name}")
            files[name] = file
    for file in notices:
        if file.name in files or file.name == "plugin.json":
            raise ValueError(f"Duplicate entry: {file.name}")
        files[file.name] = file
    if resources:
        for file in sorted(resources.rglob("*")):
            if file.is_symlink():
                raise ValueError(f"Resource cannot be a symlink: {file}")
            if file.is_dir():
                continue
            relative = file.relative_to(resources)
            name = relative.as_posix()
            if (not file.is_file() or len(relative.parts) != 2 or
                    relative.parts[0] not in {"scripts", "lua", "runtime"} or
                    not re.fullmatch(r"[A-Za-z0-9_.-]+\.lua", file.name) or
                    file.stat().st_size > 1024 * 1024 or name in files):
                raise ValueError(f"Invalid or duplicate script: {name}")
            files[name] = file
    name = name_override or manifest["name"]
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,95}", name):
        raise ValueError("Use --name for a filename-safe plugin name")
    manifest.update(platforms)
    out.mkdir(parents=True, exist_ok=True)
    target = out / f"Extend-{name}-{manifest['version']}.sve"
    with ZipFile(target, "x", compression=ZIP_STORED, allowZip64=False) as archive:
        archive.writestr("plugin.json", json.dumps(manifest, indent=2, sort_keys=True) + "\n")
        for name, file in sorted(files.items()):
            archive.write(file, name)
    if len(files) + 1 > 256 or target.stat().st_size > 64 * 1024 * 1024:
        target.unlink()
        raise ValueError("SVE exceeds the Loader's entry or size limit")
    return target


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--notice", type=Path, action="append", default=[])
    parser.add_argument("--resources", type=Path)
    parser.add_argument("--name")
    parser.add_argument("sources", type=Path, nargs="+")
    args = parser.parse_args()
    print(package(args.sources, args.out, args.notice, args.resources, args.name))
