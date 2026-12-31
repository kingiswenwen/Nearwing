"""Publish only the intended Nearwing artwork. No app, build paths or accounts."""
from pathlib import Path
import json
import os
import plistlib
import struct
import sys
import tempfile
import xml.etree.ElementTree as ET
from zipfile import ZipFile, ZIP_DEFLATED, ZipInfo

from BundleArchive import release_tag


def validate(image, data):
    if image.endswith(".svg"):
        source = ET.fromstring(data)
        if not source.tag.endswith("svg") or not source.findall(".//{*}path"):
            raise ValueError("Missing vector artwork")
        if any(node.tag.partition("}")[-1] not in
               {"svg", "defs", "linearGradient", "stop", "path", "g"} for node in source.iter()):
            raise ValueError("Unexpected content in artwork")
        if b"href" in data or b"/Users/" in data or b"script" in data:
            raise ValueError("External or interactive content in artwork")
    if image.endswith(".png"):
        if not data.startswith(b"\x89PNG\r\n\x1a\n") or len(data)<1024:
            raise ValueError("Missing raster")
        w,h=struct.unpack_from(">II",data,16)
        if w<1024 or h<320 or data[25]!=6:
            raise ValueError("Expected high-resolution RGBA artwork")
        if image=="Nearwing-AppIcon.png" and (w,h)!=(1024,1024):
            raise ValueError("Unexpected app tile size")


def publish(folder, source):
    items = {}
    variants = [name + suffix for name in ("Logo", "Bilingual", "Chinese", "Mark")
                for suffix in ("", "-Dark", "-Ink", "-White")]
    for name in variants + ["Wordmark", "Wordmark-White"]:
        for suffix in ("svg", "png"):
            filename = f"Nearwing-{name}.{suffix}"
            items[filename] = (folder / filename).read_bytes()
    for item in ("Nearwing-AppIcon.png", "Nearwing-Identity.png", "Nearwing-Sizes.png"):
        items[item] = (folder / item).read_bytes()
    # Both screen panes sit above their device frames, with the arrows in front.
    stacks = [["Exchange.svg"], ["LaptopScreen.svg", "Laptop.svg"], ["DesktopScreen.svg", "Desktop.svg"]]
    layers = [layer for stack in stacks for layer in stack]
    if sorted(p.name for p in (source / "Assets").iterdir()) != sorted(layers):
        raise ValueError("Unexpected icon artwork")
    for item in ["icon.json"] + ["Assets/" + layer for layer in layers]:
        items[f"Nearwing.icon/{item}"] = (source / item).read_bytes()
    groups = json.loads(items["Nearwing.icon/icon.json"])["groups"]
    if [[layer["image-name"] for layer in group["layers"]] for group in groups] != stacks:
        raise ValueError("Unexpected Icon Composer layer order")
    arrows = ET.fromstring(items["Nearwing.icon/Assets/Exchange.svg"]).find(".//{*}path").get("d")
    if arrows.count("M") != 2 or any(arrows.encode() not in items["Nearwing-Mark" + v + ".svg"]
                                    for v in ("", "-Dark", "-Ink", "-White")):
        raise ValueError("Missing two-way exchange artwork")
    for item,data in items.items():
        validate(item,data)
    version=release_tag(plistlib.loads(Path("App/Info.plist").read_bytes()))
    prefix="Nearwing-"+version
    dest=Path("dist")
    dest.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=".build") as tmp:
        target=Path(tmp)/f"{prefix}-Brand.zip"
        with ZipFile(target,"w",compression=ZIP_DEFLATED,compresslevel=9) as archive:
            for name in sorted(items):
                info=ZipInfo(f"Nearwing/{name}")
                info.external_attr=0o100644<<16
                archive.writestr(info,items[name],compress_type=ZIP_DEFLATED)
        with ZipFile(target) as check:
            if check.testzip() or any(check.read("Nearwing/"+key)!=data for key,data in items.items()):
                raise ValueError("Bad artwork archive")
        os.replace(target,dest/target.name)
        for name,data in items.items():
            if "/" in name: continue
            f=Path(tmp)/name
            f.write_bytes(data)
            os.replace(f,dest/name)
    print("Brand kit verified", len(items),"files for",version)


if __name__=="__main__":
    publish(Path(sys.argv[1]),Path(sys.argv[2]))
