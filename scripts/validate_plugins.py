#!/usr/bin/env python3
"""Validate plugin repository layout, version consistency, and packaging integrity."""

import hashlib
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
PLUGINS_DIR = ROOT / "plugins"
SEMVER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$")
NAME_VERSION_RE = re.compile(r'^local NAME, VERSION = "([^"]+)", "([^"]+)"', re.MULTILINE)


def validate_plugin(plugin_dir: pathlib.Path, root_readme: str) -> list[str]:
    errors = []
    plugin_name = plugin_dir.name
    lua_name = plugin_name.replace("-", "_") + ".lua"
    lua_path = plugin_dir / lua_name

    if not lua_path.exists():
        return [f"{plugin_dir}: missing main script {lua_name}"]

    text = lua_path.read_text(encoding="utf-8")
    size = len(text.encode("utf-8"))
    if size > 1024 * 1024:
        errors.append(f"{lua_path}: exceeds 1 MiB Lua plugin limit ({size} bytes)")

    match = NAME_VERSION_RE.search(text)
    if not match:
        errors.append(f"{lua_path}: missing `local NAME, VERSION = \"...\", \"...\"` declaration")
        return errors

    declared_name, version = match.group(1), match.group(2)
    if declared_name != plugin_name:
        errors.append(f"{lua_path}: NAME ({declared_name!r}) does not match directory ({plugin_name!r})")
    if not SEMVER_RE.match(version):
        errors.append(f"{lua_path}: VERSION ({version!r}) is not valid SemVer")

    readme = plugin_dir / "README.md"
    if not readme.exists():
        errors.append(f"{plugin_dir}: missing README.md")

    changelog = plugin_dir / "CHANGELOG.md"
    if not changelog.exists():
        errors.append(f"{plugin_dir}: missing CHANGELOG.md")
    else:
        cl_text = changelog.read_text(encoding="utf-8")
        if f"## [{version}]" not in cl_text:
            errors.append(f"{changelog}: missing section header `## [{version}]`")

    if f"`{plugin_name}`" not in root_readme:
        errors.append(f"README.md: plugin `{plugin_name}` not listed")
    if f"`{version}`" not in root_readme:
        errors.append(f"README.md: version `{version}` for `{plugin_name}` not listed")

    digest = hashlib.sha256(lua_path.read_bytes()).hexdigest()
    print(f"[OK] {plugin_name} v{version} ({size} bytes, sha256={digest[:16]}...)")
    return errors


def main() -> int:
    root_readme_path = ROOT / "README.md"
    if not root_readme_path.exists():
        print("ERROR: missing root README.md", file=sys.stderr)
        return 1
    root_readme = root_readme_path.read_text(encoding="utf-8")

    plugin_dirs = sorted(p for p in PLUGINS_DIR.iterdir() if p.is_dir())
    if not plugin_dirs:
        print("ERROR: no plugins found under plugins/", file=sys.stderr)
        return 1

    all_errors = []
    for pdir in plugin_dirs:
        all_errors.extend(validate_plugin(pdir, root_readme))

    if all_errors:
        for err in all_errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
