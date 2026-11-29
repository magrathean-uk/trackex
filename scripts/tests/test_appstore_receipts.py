"""tools/appstore/receipts.py: attachment export keeps only appstore-* PNGs byte for byte, and receipts record
size and hash per kind without dropping the other kind's entries."""
import hashlib
import importlib.util
import json
import os
import struct
import tempfile
import unittest
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
spec = importlib.util.spec_from_file_location("receipts", os.path.join(ROOT, "tools", "appstore", "receipts.py"))
receipts = importlib.util.module_from_spec(spec)
spec.loader.exec_module(receipts)


def png(width, height):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    raw = b"".join(b"\x00" + b"\x00" * width * 3 for _ in range(height))
    return (receipts.PNG_SIGNATURE + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


class ReceiptsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, path, data):
        with open(path, "wb") as f:
            f.write(data)

    def test_export_keeps_only_appstore_pngs_unchanged(self):
        raw = os.path.join(self.dir, "raw")
        os.makedirs(raw)
        uuid = "0123ABCD-0000-1111-2222-333344445555"
        self.write(os.path.join(raw, "a.png"), png(3, 2))
        self.write(os.path.join(raw, "b.png"), png(1, 1))
        self.write(os.path.join(raw, "c.txt"), b"log")
        manifest = [{"attachments": [
            {"exportedFileName": "a.png", "suggestedHumanReadableName": f"appstore-01-map_0_{uuid}.png"},
            {"exportedFileName": "b.png", "suggestedHumanReadableName": f"design-map_1_{uuid}.png"},
            {"exportedFileName": "c.txt", "suggestedHumanReadableName": "appstore-log.txt"},
        ]}]
        with open(os.path.join(raw, "manifest.json"), "w") as f:
            json.dump(manifest, f)
        out = os.path.join(self.dir, "out")
        self.assertEqual(receipts.export(raw, out), ["appstore-01-map.png"])
        with open(os.path.join(out, "appstore-01-map.png"), "rb") as f:
            self.assertEqual(f.read(), png(3, 2))

    def test_export_without_appstore_attachment_fails(self):
        raw = os.path.join(self.dir, "raw")
        os.makedirs(raw)
        with open(os.path.join(raw, "manifest.json"), "w") as f:
            json.dump([{"attachments": []}], f)
        with self.assertRaises(SystemExit):
            receipts.export(raw, os.path.join(self.dir, "out"))

    def test_receipts_record_size_hash_and_keep_other_kind(self):
        phone = os.path.join(self.dir, "iphone")
        watch = os.path.join(self.dir, "watch")
        os.makedirs(phone)
        os.makedirs(watch)
        data = png(1320, 4)
        self.write(os.path.join(phone, "appstore-01-map.png"), data)
        self.write(os.path.join(watch, "appstore-watch-01-status.png"), png(422, 514))
        path = os.path.join(self.dir, "receipts.json")
        receipts.receipts(watch, path, "1.0 (18)", "abc", "Apple Watch Ultra 4 (49mm)", "watchOS 27.2", "watch")
        receipts.receipts(phone, path, "1.0 (18)", "abc", "iPhone 17 Pro Max", "iOS 27.2", "iphone")
        doc = receipts.receipts(phone, path, "1.0 (18)", "def", "iPhone 17 Pro Max", "iOS 27.2", "iphone")
        kinds = sorted(e["kind"] for e in doc["screenshots"])
        self.assertEqual(kinds, ["iphone", "watch"], "a rerun replaces its own kind only")
        entry = next(e for e in doc["screenshots"] if e["kind"] == "iphone")
        self.assertEqual((entry["width"], entry["height"]), (1320, 4))
        self.assertEqual(entry["sha256"], hashlib.sha256(data).hexdigest())
        self.assertEqual(entry["commit"], "def")
        watch_entry = next(e for e in doc["screenshots"] if e["kind"] == "watch")
        self.assertEqual((watch_entry["width"], watch_entry["height"]), (422, 514))

    def test_png_size_rejects_other_files(self):
        path = os.path.join(self.dir, "x.png")
        self.write(path, b"not a png at all, just text")
        with self.assertRaises(ValueError):
            receipts.png_size(path)


if __name__ == "__main__":
    unittest.main()
