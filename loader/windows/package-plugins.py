"""Write one release ZIP per Windows plugin package produced by build.py."""

import argparse
import json
import re
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile


def package_plugins(build_directory: Path, output_directory: Path) -> None:
    manifests = sorted((build_directory / "plugins").glob("*/plugin.json"))
    if not manifests:
        raise SystemExit("The Windows build contains no plugin packages.")

    output_directory.mkdir(parents=True, exist_ok=True)
    license_file = Path(__file__).resolve().parents[2] / "LICENSE"
    notices_file = build_directory / "THIRD-PARTY-NOTICES.txt"
    for manifest_path in manifests:
        package = manifest_path.parent
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        plugin_id = manifest["id"]
        version = manifest["version"]
        if (
            manifest["schema"] != 1
            or plugin_id != package.name
            or not re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]{0,95}", plugin_id)
            or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", version)
        ):
            raise SystemExit(f"Invalid plugin manifest: {manifest_path}")

        library = manifest.get("nativeLibraries", {}).get("windows-x86_64")
        if manifest.get("nativeLibraries") and (
            not library or not (package / library).resolve().is_relative_to(package.resolve())
            or not (package / library).is_file()
        ):
            raise SystemExit(f"Missing Windows x64 library: {manifest_path}")

        destination = output_directory / f"{plugin_id}-{version}-windows-x64.zip"
        with ZipFile(destination, "w", ZIP_DEFLATED) as archive:
            for path in sorted(package.rglob("*")):
                if path.is_file():
                    archive.write(path, path.relative_to(package.parent).as_posix())
            archive.write(license_file, "LICENSE.txt")
            archive.write(notices_file, "THIRD-PARTY-NOTICES.txt")
        print(destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-directory", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    arguments = parser.parse_args()
    package_plugins(arguments.build_directory, arguments.out)
