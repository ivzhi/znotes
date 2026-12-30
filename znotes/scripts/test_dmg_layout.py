#!/usr/bin/env python3
"""Tests of scripts/dmg_layout.py: python3 scripts/test_dmg_layout.py"""
import plistlib
import struct
import unittest

import dmg_layout


def read(data: bytes) -> dict:
    """The records of a .DS_Store: (file, what) -> value. Follows the offsets of the file, as Finder does."""
    data = data[4:]
    magic, root, size, again = struct.unpack_from(">4sIII", data)
    assert magic == b"Bud1" and root == again
    count = struct.unpack_from(">I", data, root)[0]
    blocks = struct.unpack_from(f">{count}I", data, root + 8)
    at = root + 8 + 256 * 4
    assert data[at:at + 9] == b"\0\0\0\1\4DSDB"
    tree = blocks[struct.unpack_from(">I", data, at + 9)[0]]
    at += 13
    taken = [(0, 32)] + [(b & ~31, 1 << (b & 31)) for b in blocks]
    for power in range(32):
        number = struct.unpack_from(">I", data, at)[0]
        taken += [(offset, 1 << power) for offset in struct.unpack_from(f">{number}I", data, at + 4)]
        at += 4 + 4 * number
    assert at <= root + size
    # Used and free blocks cover everything and do not overlap.
    end = 0
    for offset, length in sorted(taken):
        assert offset == end and offset % length == 0, (offset, length)
        end += length
    assert end == 1 << 31
    node, depth, total, nodes, _ = struct.unpack_from(">5I", data, tree & ~31)
    assert (depth, nodes) == (0, 1)
    at = blocks[node] & ~31
    assert struct.unpack_from(">II", data, at) == (0, total)
    at, result = at + 8, {}
    for _ in range(total):
        length = 2 * struct.unpack_from(">I", data, at)[0]
        name = data[at + 4:at + 4 + length].decode("utf-16-be")
        at += 4 + length
        what, kind = data[at:at + 4].decode(), data[at + 4:at + 8]
        at += 8
        length = 4
        if kind == b"blob":
            length = struct.unpack_from(">I", data, at)[0]
            at += 4
        result[name, what] = data[at:at + length]
        at += length
    return result


class Layout(unittest.TestCase):
    def setUp(self):
        self.alias = dmg_layout.alias("znotes", 1_700_000_000.5, "folder/picture.tiff", 20, 21, 1_700_000_001)
        self.records = read(dmg_layout.ds_store(dmg_layout.records(self.alias)))

    def test_window(self):
        window = plistlib.loads(self.records[".", "bwsp"])
        self.assertEqual(window.pop("WindowBounds"), "{{200, 200}, {640, 428}}")
        self.assertEqual(window.pop("SidebarWidth"), 0)
        self.assertEqual(set(window.values()), {False}, "every panel is hidden")
        self.assertEqual(self.records[".", "icvl"], b"icnv")

    def test_icons(self):
        icons = plistlib.loads(self.records[".", "icvp"])
        self.assertEqual((icons["iconSize"], icons["arrangeBy"], icons["backgroundType"]), (128, "none", 2))
        self.assertEqual(icons["backgroundImageAlias"], self.alias)
        places = {name: struct.unpack_from(">II", value) for (name, what), value in self.records.items() if what == "Iloc"}
        self.assertEqual(places, dmg_layout.PLACES)

    def test_alias(self):
        self.assertEqual(struct.unpack_from(">HH", self.alias, 4), (len(self.alias), 2))
        self.assertEqual(self.alias[10:17], b"\6znotes")
        at, tags = 150, {}
        while True:
            tag, length = struct.unpack_from(">hH", self.alias, at)
            if tag == -1:
                break
            tags[tag] = self.alias[at + 4:at + 4 + length]
            at += 4 + length + length % 2
        self.assertEqual(at + 4, len(self.alias))
        self.assertEqual((tags[18], tags[19]), (b"/folder/picture.tiff", b"/Volumes/znotes"))
        self.assertEqual(tags[1], struct.pack(">I", 20))


if __name__ == "__main__":
    unittest.main()
