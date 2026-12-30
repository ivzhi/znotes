#!/usr/bin/env python3
"""The look of the window of the disk image: writes the .DS_Store that Finder reads. Called by dmg.sh.

  dmg_layout.py <mounted volume> <image of the background, a path in the volume>

Usually Finder writes this file itself, told by AppleScript. That needs an unlocked screen and a permission, takes seconds
and does not always work in CI. So the file is written here: everything in it is known, and nothing is about this machine.
Finder has no documentation of the format: https://metacpan.org/dist/Mac-Finder-DSStore/view/DSStoreFormat.pod
"""
import os
import plistlib
import struct
import sys

VOLUME = "znotes"
# In points. The picture is drawn for the same places: dmg-background.swift gets them from `--places`.
WIDTH, HEIGHT = 640, 400
TITLE_BAR = 28  # the size of a window includes it
ICON = 128
PLACES = {"znotes.app": (170, 180), "Applications": (470, 180)}

HFS_EPOCH = 2082844800  # seconds from 1904 to 1970
NODE_SIZE = 4096


def alias(volume, volume_created, path, folder_id, file_id, file_created):
    """An alias record (version 2) of a file in a folder of the volume: Finder finds the picture with it.

    A bookmark, the newer kind, made by macOS has the name of the user in it. This one has only what is given."""
    folder, name = path.split("/")
    created, file_created = int(volume_created) + HFS_EPOCH, int(file_created) + HFS_EPOCH

    def pascal(text, size):
        data = text.encode("ascii")
        assert len(data) < size
        return struct.pack(f">B{size - 1}s", len(data), data)

    def unicode(text):
        return struct.pack(">H", len(text)) + text.encode("utf-16-be")

    body = struct.pack(">h", 0) + pascal(volume, 28)  # 0: a file
    body += struct.pack(">I2shI", created, b"H+", 5, folder_id)  # 5: a disk that can be ejected
    body += pascal(name, 64) + struct.pack(">II4s4s", file_id, file_created, b"\0" * 4, b"\0" * 4)
    body += struct.pack(">hhI2s10s", -1, -1, 0, b"\0" * 2, b"\0" * 10)
    for tag, data in (
        (0, folder.encode("ascii")),
        (1, struct.pack(">I", folder_id)),
        (2, f"{volume}:{folder}:{name}".encode("ascii")),
        (14, unicode(name)),
        (15, unicode(volume)),
        (16, struct.pack(">Q", created << 16)),
        (17, struct.pack(">Q", file_created << 16)),
        (18, f"/{path}".encode("ascii")),
        (19, f"/Volumes/{volume}".encode("ascii")),
    ):
        body += struct.pack(">hH", tag, len(data)) + data + b"\0" * (len(data) % 2)
    body += struct.pack(">hH", -1, 0)
    return struct.pack(">4sHH", b"\0" * 4, len(body) + 8, 2) + body


def records(background):
    """(file, what, type, value); "." is the window itself."""
    window = {
        "WindowBounds": f"{{{{200, 200}}, {{{WIDTH}, {HEIGHT + TITLE_BAR}}}}}",
        "ShowSidebar": False, "ContainerShowSidebar": False, "ShowToolbar": False, "ShowTabView": False,
        "ShowPathbar": False, "ShowStatusBar": False, "PreviewPaneVisibility": False, "SidebarWidth": 0,
    }
    icons = {
        "viewOptionsVersion": 1, "arrangeBy": "none", "iconSize": float(ICON), "textSize": 13.0, "labelOnBottom": True,
        "showIconPreview": True, "showItemInfo": False, "gridSpacing": 100.0, "gridOffsetX": 0.0, "gridOffsetY": 0.0,
        "scrollPositionX": 0.0, "scrollPositionY": 0.0,
        "backgroundType": 2, "backgroundImageAlias": background,  # 2: a picture
        "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
    }

    def blob(value):
        return struct.pack(">I", len(value)) + value

    rows = [(".", b"bwsp", b"blob", blob(plistlib.dumps(window, fmt=plistlib.FMT_BINARY))),
            (".", b"icvp", b"blob", blob(plistlib.dumps(icons, fmt=plistlib.FMT_BINARY))),
            (".", b"icvl", b"type", b"icnv"),  # icons, whatever view the user has chosen for other folders
            (".", b"vSrn", b"long", struct.pack(">I", 1))]
    rows += [(name, b"Iloc", b"blob", blob(struct.pack(">II", x, y) + b"\xff" * 6 + b"\0\0"))
             for name, (x, y) in PLACES.items()]
    return sorted(rows, key=lambda row: (row[0].lower(), row[1]))


def ds_store(rows):
    """The file: blocks of a buddy allocator, and in them a B-tree, here of one node."""
    node = struct.pack(">II", 0, len(rows))
    for name, what, kind, value in rows:
        node += struct.pack(">I", len(name)) + name.encode("utf-16-be") + what + kind + value
    assert len(node) <= NODE_SIZE, "more than one node is needed"
    # Block 1: where the tree is, its depth, the number of records and of nodes, the size of a node.
    tree = struct.pack(">5I", 2, 0, len(rows), 1, NODE_SIZE)

    # The sizes of blocks are powers of two, and a block begins at a multiple of its size. The header takes the first 32 bytes.
    tree_at, root_at, node_at = (32, 5), (2048, 11), (4096, 12)
    blocks = [offset | power for offset, power in (root_at, tree_at, node_at)]
    root = struct.pack(">II", len(blocks), 0) + struct.pack(">256I", *blocks, *[0] * (256 - len(blocks)))
    root += struct.pack(">I", 1) + b"\x04DSDB" + struct.pack(">I", 1)
    # What is free: one block of every other size, up to 2 GB in all.
    for power in range(32):
        free = [] if power < 6 or power in (root_at[1], node_at[1]) or power == 31 else [1 << power]
        root += struct.pack(f">I{len(free)}I", len(free), *free)
    assert len(root) <= 1 << root_at[1]

    # Offsets are counted from the fifth byte of the file.
    data = bytearray(node_at[0] + NODE_SIZE)
    # The last 16 bytes: their meaning is not known, Finder writes them.
    header = struct.pack(">4sIII", b"Bud1", root_at[0], 1 << root_at[1], root_at[0])
    header += bytes.fromhex("0000100c 00000087 0000200b 00000000")
    for offset, block in ((0, header), (tree_at[0], tree), (root_at[0], root), (node_at[0], node)):
        data[offset:offset + len(block)] = block
    return struct.pack(">I", 1) + bytes(data)


def main(args):
    if args == ["--places"]:
        print(WIDTH, HEIGHT, ICON, *PLACES["znotes.app"], *PLACES["Applications"])
        return
    if len(args) != 2:
        sys.exit("usage: dmg_layout.py <mounted volume> <folder/image>")
    root, background = args
    volume, folder, picture = (os.stat(os.path.join(root, p)) for p in ("", os.path.dirname(background), background))
    record = alias(VOLUME, volume.st_birthtime, background, folder.st_ino, picture.st_ino, picture.st_birthtime)
    with open(os.path.join(root, ".DS_Store"), "wb") as f:
        f.write(ds_store(records(record)))


if __name__ == "__main__":
    main(sys.argv[1:])
