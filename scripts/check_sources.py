"""Compare Swift files on disk with Xcode target sources (macOS CI)."""
from collections import Counter
import json
from pathlib import Path
import subprocess

project = json.loads(subprocess.check_output([
    "plutil", "-convert", "json", "-o", "-", "MediaLite.xcodeproj/project.pbxproj"
]))
expected_top_keys = {"archiveVersion", "classes", "objectVersion", "objects", "rootObject"}
unexpected_top = set(project.keys()) - expected_top_keys
if unexpected_top:
    raise SystemExit(f"pbxproj has unexpected top-level keys outside objects: {sorted(unexpected_top)}")
objects = project["objects"]
root_project = objects[project["rootObject"]]
for ref in root_project.get("packageReferences", []):
    pkg = objects.get(ref)
    if not pkg or pkg.get("isa") not in ("XCRemoteSwiftPackageReference", "XCLocalSwiftPackageReference"):
        raise SystemExit(f"Dangling or invalid packageReference in PBXProject: {ref}")
for obj_id, obj in objects.items():
    if obj.get("isa") == "PBXBuildFile" and "productRef" in obj:
        dep = objects.get(obj["productRef"])
        if not dep or dep.get("isa") != "XCSwiftPackageProductDependency":
            raise SystemExit(f"Dangling productRef in PBXBuildFile {obj_id}: {obj['productRef']}")
paths = {}


def visit(key, parent):
    item = objects[key]
    path = parent / item.get("path", "")
    paths[key] = path
    for child in item.get("children", []):
        visit(child, path)


visit(root_project["mainGroup"], Path("."))
for name in ("MediaLite", "MediaLiteTests"):
    target = next(t for t in objects.values()
                  if t["isa"] == "PBXNativeTarget" and t["name"] == name)
    for dep_id in target.get("packageProductDependencies", []):
        dep = objects.get(dep_id)
        if not dep or dep.get("isa") != "XCSwiftPackageProductDependency":
            raise SystemExit(f"{name} has dangling packageProductDependency: {dep_id}")
        pkg_id = dep.get("package")
        if pkg_id not in objects:
            raise SystemExit(f"{name} product dependency {dep_id} references missing package: {pkg_id}")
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
