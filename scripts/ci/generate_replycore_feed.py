#!/usr/bin/env python3
"""Generate replycore's standalone SideStore source feed (apps_sidestore.json).

The standalone build's built-in source points at this feed in the
replycore/SideStore nightly release, so the standalone SideStore can
update itself. The feed is rebuilt from the committed template
(scripts/ci/apps_sidestore.json) plus the just-built IPA: version
and size come from the IPA itself, so the feed always describes
the package sitting next to it in the release.

Usage:
    generate_replycore_feed.py --ipa SideStore.ipa \
        --template scripts/ci/apps_sidestore.json \
        --output apps_sidestore.json --commit <short-sha> \
        [--previous <previously published apps_sidestore.json>]

Channels: the nightly channel is rebuilt from the just-built IPA
on every run. The stable / alpha channels only change on an
explicit promotion, so they are carried over from the previously
published feed when one is supplied (the committed template is
the fallback for the first channeled build). A carried-over
channel whose download points outside this repository's
per-version releases is a leftover, not a promotion, and
is dropped.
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


def preserved_channels(previous_app, template_app):
    """Pick the non-nightly channels that survive a regeneration.

    The previously published feed is the live truth and wins; the
    committed template is the fallback (first channeled build, or
    the previous feed could not be read). A stable entry is only
    a real promotion when it points at a permanent per-version
    release asset in this repository: a 0.0.0 placeholder, an
    entry pointing at the rolling nightly asset (overwritten by
    the next build), or one pointing outside this repository's
    releases is a leftover, not a promotion, and is ignored.
    """
    picked = {}
    for source in (previous_app, template_app):
        if not source:
            continue
        for channel in source.get("releaseChannels", []):
            track = channel.get("track")
            if not track or track == "nightly" or track in picked:
                continue
            releases = channel.get("releases") or []
            if not releases:
                continue
            first = releases[0]
            if track == "stable" and (
                first.get("version") == "0.0.0"
                or "/releases/download/nightly/" in first.get("downloadURL", "")
                or not first.get("downloadURL", "").startswith(
                    "https://github.com/replycore/SideStore/releases/download/"
                )
            ):
                continue
            picked[track] = channel
    ordered = [picked[t] for t in ("stable", "alpha") if t in picked]
    ordered.extend(
        channel
        for track, channel in picked.items()
        if track not in ("stable", "alpha")
    )
    return ordered


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--ipa", required=True)
    parser.add_argument("--template", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--commit", default="")
    parser.add_argument("--previous", default="")
    args = parser.parse_args()

    with open(args.template, "r", encoding="utf-8") as f:
        feed = json.load(f)

    previous_app = None
    if args.previous and os.path.exists(args.previous):
        try:
            with open(args.previous, "r", encoding="utf-8") as f:
                previous_app = json.load(f)["apps"][0]
        except Exception:
            previous_app = None

    version = read_ipa_version(args.ipa)
    size = os.path.getsize(args.ipa)
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    note = (
        f"构建自提交 {args.commit}：当前已发布的独立版版本。"
        if args.commit
        else "当前已发布的独立版版本。"
    )

    app = feed["apps"][0]
    # Top-level version / versions / downloadURL / size stay
    # nightly on purpose: the in-app updater picks a release from
    # releaseChannels (stable by default, nightly when beta
    # updates are on) and only falls back to these fields when no
    # channel has releases, so they keep describing the latest
    # build overall.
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
    nightly_channel = {"track": "nightly", "releases": [dict(version_entry)]}
    app["releaseChannels"] = [nightly_channel] + preserved_channels(
        previous_app, app
    )

    with open(args.output, "w", encoding="utf-8") as f:
        json.dump(feed, f, ensure_ascii=False, indent=2)

    print(f"Wrote {args.output}: SideStore {version}, {size} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
