"""Build a script module or combine platform builds for a native Extend plugin."""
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
        if "scriptModule" in plugin and plugin.keys() & {"nativeLibraries", "nativeHelpers", "startupGuard"}:
            raise ValueError(f"Script modules cannot load native code: {folder}")
        libraries = plugin.pop("nativeLibraries", {})
        helpers = plugin.pop("nativeHelpers", {})
        guards = plugin.pop("startupGuard", {})
        if manifest is None:
            manifest = plugin
        if (plugin != manifest or plugin.get("schema") != 1 or
                not re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]{0,95}", plugin["id"]) or
                not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", plugin["version"]) or
                set(helpers) - libraries.keys() or set(guards) - libraries.keys()):
            raise ValueError(f"Inconsistent plugin manifest in {folder}")
        for key, items in (("nativeLibraries", libraries), ("nativeHelpers", helpers), ("startupGuard", guards)):
            if items:
                entries = platforms.setdefault(key, {})
                if entries.keys() & items.keys():
                    raise ValueError(f"Duplicate platform in {folder}")
                entries.update(items)
        if "scriptModule" in plugin:
            modules = {
                "opensv2.lua-extend": ("Lua Extend", "lua/sv2_extend.lua"),
                "opensv2.javascript-extend": ("JS Extend", "sv2_extend.js"),
            }
            if (len(sources) != 1 or resources or plugin.get("loaderAPI") != 1 or
                    plugin.get("enabled") is not True or plugin.get("requires") != {"loader": ">=0.13.2"} or
                    set(plugin) - {"schema", "id", "name", "version", "loaderAPI", "requires",
                                   "scriptModule", "enabled", "updateURL"} or
                    modules.get(plugin["id"]) != (plugin["name"], plugin["scriptModule"]) or
                    any(notice.name != "LICENSE.txt" for notice in notices)):
                raise ValueError(f"Invalid script module in {folder}")
            paths = {plugin["scriptModule"]}
            if name_override is None:
                name_override = plugin["name"].split()[0]
        else:
            if not libraries:
                raise ValueError(f"Missing native libraries in {folder}")
            paths = set(libraries.values())
        for binaries in helpers.values():
            paths.update(binaries)
        for name in paths:
            relative = PurePosixPath(name)
            file = folder / relative
            if (relative.is_absolute() or ".." in relative.parts or "\\" in name or
                    relative.as_posix() != name or ":" in name or file.resolve() != file.absolute()
                    or not file.is_file() or name in files or name == "plugin.json"):
                raise ValueError(f"Invalid or duplicate file: {name}")
            if "scriptModule" in plugin:
                if not 0 < file.stat().st_size <= 1024 * 1024:
                    raise ValueError(f"Invalid script module size: {name}")
                code = file.read_bytes().decode("ascii" if name.endswith(".js") else "utf-8")
                if "\x00" in code:
                    raise ValueError(f"Invalid script module: {name}")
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
