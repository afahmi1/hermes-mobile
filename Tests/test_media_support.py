"""The image-attachment capability check runs inside /m/health, /m/capabilities and every photo send. A transient
failure while Hermes's modules import (bridge.log: "Unhandled KeyError on GET /m/health", a 500, on the first
health check after a restart) must answer "not now" and ask again, never fail the request or stick."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import io
import sys
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_media as media
import hermes_mobile_bridge as bridge


class _Flaky:
    """A module whose names can't be read yet, the way a module mid-import in another thread looks."""
    def __getattr__(self, name):
        raise KeyError(name)


class _Ready:
    @staticmethod
    def admit_attachments():
        pass

    @staticmethod
    def get_image_cache_dir():
        pass


class _Pil:
    class Image:
        @staticmethod
        def open():
            pass


class MediaSupportTest(unittest.TestCase):
    def setUp(self):
        self.saved = list(media._SUPPORTED)
        media._SUPPORTED.clear()

    def tearDown(self):
        media._SUPPORTED[:] = self.saved

    def modules(self, ingress):
        return {"gateway.session_ingress_media": ingress, "gateway.platforms.base": _Ready(), "PIL": _Pil}

    def test_a_transient_import_fault_is_not_raised_and_not_remembered(self):
        with patch.dict(sys.modules, self.modules(_Flaky())), redirect_stderr(io.StringIO()) as err:
            self.assertFalse(media.supported())
        self.assertIn("KeyError", err.getvalue())
        with patch.dict(sys.modules, self.modules(_Ready())):
            self.assertTrue(media.supported())
        with patch.dict(sys.modules, self.modules(_Flaky())):
            self.assertTrue(media.supported())  # settled now: no more imports

    def test_a_missing_module_is_a_settled_no(self):
        with patch.dict(sys.modules, {"gateway.session_ingress_media": None}):
            self.assertFalse(media.supported())
        with patch.dict(sys.modules, self.modules(_Ready())):
            self.assertFalse(media.supported())

    def test_health_answers_through_a_transient_fault(self):
        with patch.dict(sys.modules, self.modules(_Flaky())), redirect_stderr(io.StringIO()), \
                patch.object(bridge, "gw", side_effect=ConnectionRefusedError()):
            body = bridge.health()
        self.assertFalse(body["image_attachments"])
        self.assertIn("phase", body)


if __name__ == "__main__":
    unittest.main()
