"""Rename only display strings in the staged local app, before signing."""
import json
import plistlib
import subprocess
import sys
from pathlib import Path

contents = Path(sys.argv[1]) / "Contents"
resources = contents / "Resources"
info = contents / "Info.plist"
metadata = plistlib.loads(info.read_bytes())
name = metadata["CFBundleDisplayName"]
for key in metadata:
    if key.endswith("UsageDescription"):
        metadata[key] = metadata[key].replace("Shotnix", name)
info.write_bytes(plistlib.dumps(metadata))

for path in resources.glob("*.lproj/InfoPlist.strings"):
    subprocess.run(["plutil", "-convert", "xml1", path], check=True)
    values = plistlib.loads(path.read_bytes())
    for key in values:
        if key.endswith("UsageDescription"):
            values[key] = values[key].replace("Shotnix", name)
    path.write_bytes(plistlib.dumps(values))

# English normally falls back to the original key. Supply explicit values
# for branded keys in both the SwiftUI and ShotnixCore lookup tables.
catalog = json.loads(Path("Localization/Localizable.xcstrings").read_text())
keys = [k for k in catalog["strings"] if "shotnix" in k.lower() and "Shotnix Contributors" not in k]


def rename(value):
    if isinstance(value, dict):
        return {k: rename(v) for k, v in value.items()}
    return value.replace("Shotnix", name).replace("SHOTNIX", name.upper()) if isinstance(value, str) else value


for root in (resources, resources / "Shotnix_ShotnixCore.bundle"):
    for path in root.glob("*.lproj/Localizable.strings"):
        plural_path = path.with_suffix(".stringsdict")
        plurals = plistlib.loads(plural_path.read_bytes()) if plural_path.exists() else {}
        values = plistlib.loads(path.read_bytes())
        for key in keys:
            if key in plurals:
                plurals[key] = rename(plurals[key])
            else:
                values[key] = rename(values.get(key, key))
        path.write_bytes(plistlib.dumps(values))
        if plurals:
            plural_path.write_bytes(plistlib.dumps(plurals))
