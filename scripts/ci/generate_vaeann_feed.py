#!/usr/bin/env python3
"""Generate Ann's standalone SideStore source feed (apps_sidestore.json).

The standalone build's built-in source points at this feed in the
vaeann/SideStore nightly release, so the standalone SideStore can
update itself. The feed is rebuilt from the committed template
(scripts/ci/apps_sidestore.json) plus the just-built IPA: version
and size come from the IPA itself, so the feed always describes
the package sitting next to it in the release.

Usage:
    generate_vaeann_feed.py --ipa SideStore.ipa \
        --template scripts/ci/apps_sidestore.json \
        --output apps_sidestore.json --commit <short-sha>
"""

import argparse
import json
import os
import plistlib
import sys
import zipfile
from datetime import datetime, timezone


def read_ipa_version(ipa_path):
    with zipfile.ZipFile(ipa_path) as zf:
        plist_name = next(
            name
            for name in zf.namelist()
            if name.startswith("Payload/")
            and name.endswith(".app/Info.plist")
            and name.count("/") == 2
        )
        info = plistlib.loads(zf.read(plist_name))
    return info["CFBundleShortVersionString"]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--ipa", required=True)
    parser.add_argument("--template", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--commit", default="")
    args = parser.parse_args()

    with open(args.template, "r", encoding="utf-8") as f:
        feed = json.load(f)

    version = read_ipa_version(args.ipa)
    size = os.path.getsize(args.ipa)
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    note = (
        f"构建自提交 {args.commit}：当前已发布的独立版版本。"
        if args.commit
        else "当前已发布的独立版版本。"
    )

    app = feed["apps"][0]
    app["version"] = version
    app["versionDate"] = now
    app["versionDescription"] = note
    app["size"] = size

    version_entry = {
        "version": version,
        "date": now,
        "localizedDescription": note,
        "downloadURL": app["downloadURL"],
        "size": size,
    }
    app["versions"] = [version_entry]
    for channel in app.get("releaseChannels", []):
        channel["releases"] = [dict(version_entry)]

    with open(args.output, "w", encoding="utf-8") as f:
        json.dump(feed, f, ensure_ascii=False, indent=2)

    print(f"Wrote {args.output}: SideStore {version}, {size} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
