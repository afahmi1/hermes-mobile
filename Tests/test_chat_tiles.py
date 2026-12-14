"""Exercise image negotiation after the bridge has checked the chat's own file references."""
import _isolation  # noqa: F401
import io
import random
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from PIL import Image
from test_compression import Reply, bridge


class ChatTileTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.photo = self.root / "photo.jpg"
        self.enterContext(patch.object(bridge, "profile_ids", return_value=["default"]))
        self.enterContext(patch.object(bridge, "user_media_roots", return_value=[self.root]))
        self.enterContext(patch.object(bridge, "assistant_media_roots", return_value=[]))

    def get(self, path, headers=None, *, visible=True, method="GET"):
        url = "/m/chat/default/demo/media/" + bridge.transcript._digest(path)
        response = Reply(None, command=method, path=url)
        response.headers.update({"X-Hermes-Preview": "tile-v1"} if headers is None else headers)
        rows = (("user", "MEDIA:" + str(path)) for _ in range(int(visible)))
        with patch.object(bridge, "_session_body_rows", return_value=rows):
            response.chat_route(url, {})
        return int(response.wfile.getvalue().split()[1]), *response.parts()

    def photo_fixture(self, seed=7):
        image = Image.frombytes("RGB", (2400, 1600), random.Random(seed).randbytes(2400 * 1600 * 3))
        exif = Image.Exif()
        exif[274] = 6
        exif[270] = "private camera note"
        image.save(self.photo, quality=94, exif=exif)

    def test_small_upright_tile_and_conditional_reopen(self):
        self.photo_fixture()
        status, headers, tile = self.get(self.photo)
        self.assertEqual(status, 200)
        self.assertLess(len(tile), self.photo.stat().st_size // 3)
        with Image.open(io.BytesIO(tile)) as im:
            self.assertEqual(im.size, (800, 1200))
            self.assertFalse(im.getexif())
        self.assertEqual(headers["content-type"], "image/jpeg")
        self.assertIn("X-Hermes-Preview", headers["vary"])
        conditional = {"X-Hermes-Preview": "tile-v1", "If-None-Match": headers["etag"]}
        with patch.object(Image, "open", side_effect=AssertionError("decoded twice")):
            status, _, body = self.get(self.photo, conditional)
            self.assertEqual((status, body), (304, b""))
        self.assertEqual(self.get(self.photo, conditional, visible=False)[0], 404)
        self.photo_fixture(12)
        status, updated, new_tile = self.get(self.photo, conditional)
        self.assertEqual(status, 200)
        self.assertNotEqual(updated["etag"], headers["etag"])
        self.assertNotEqual(new_tile, tile)

    def test_original_for_older_clients_ranges_and_unknown_hints(self):
        self.photo_fixture()
        original = self.photo.read_bytes()
        for headers in ({}, {"X-Hermes-Preview": "future"}):
            self.assertEqual(self.get(self.photo, headers)[2], original)
        status, headers, body = self.get(self.photo, {"Range": "bytes=2-12", "X-Hermes-Preview": "tile-v1"})
        self.assertEqual((status, body), (206, original[2:13]))
        self.assertEqual(self.get(self.photo, method="HEAD")[2], b"")

    def test_transparency_and_fallbacks(self):
        png = self.root / "transparent.png"
        image = Image.frombytes("RGBA", (1600, 400), random.Random(5).randbytes(1600 * 400 * 4))
        image.save(png)
        _, headers, data = self.get(png)
        self.assertEqual(headers["content-type"], "image/png")
        with Image.open(io.BytesIO(data)) as im:
            self.assertEqual((im.size, im.mode), ((1200, 300), "RGBA"))
        image.save(png, save_all=True, append_images=[image.transpose(Image.Transpose.FLIP_TOP_BOTTOM)])
        self.assertEqual(self.get(png)[2], png.read_bytes())
        self.photo.write_bytes(b"broken")
        self.assertEqual(self.get(self.photo)[2], b"broken")
        self.photo_fixture()
        with patch.dict("sys.modules", {"PIL": None}):
            self.assertEqual(self.get(self.photo)[2], self.photo.read_bytes())
