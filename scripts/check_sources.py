"""Compare Swift files on disk with Xcode target sources (macOS CI)."""
from collections import Counter
import json
from pathlib import Path
import subprocess

project = json.loads(subprocess.check_output([
    "plutil", "-convert", "json", "-o", "-", "MediaLite.xcodeproj/project.pbxproj"
]))
objects = project["objects"]
paths = {}


def visit(key, parent):
    item = objects[key]
    path = parent / item.get("path", "")
    paths[key] = path
    for child in item.get("children", []):
        visit(child, path)


visit(objects[project["rootObject"]]["mainGroup"], Path("."))
for name in ("MediaLite", "MediaLiteTests"):
    target = next(t for t in objects.values()
                  if t["isa"] == "PBXNativeTarget" and t["name"] == name)
    actual = Counter()
    for key in target["buildPhases"]:
        phase = objects[key]
        if phase["isa"] == "PBXSourcesBuildPhase":
            for build in phase["files"]:
                path = paths[objects[build]["fileRef"]]
                if path.suffix == ".swift":
                    actual[path] += 1
    expected = Counter(Path(name).rglob("*.swift"))
    if not expected or actual != expected:
        raise SystemExit(f"{name} missing {expected - actual}, unexpected {actual - expected}")
    print(f"{name} includes {len(expected)} Swift files")
