"""Run with Hermes's Python and the paths of the two GIFs and the MP4. Uses only a temporary chat."""
import http.client
import shutil
import sys
import tempfile
import threading
from http.server import HTTPServer
from pathlib import Path

import _isolation  # isolate before importing the bridge

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
from gateway.platforms.api_server import APIServerAdapter
from gateway.platforms.base import BasePlatformAdapter
import bridge_transcript as transcript
from hermes_mobile_bridge import H


def probe(files, home):
    roots = [home]
    directory = home / "cache/generated/playback-test"
    directory.mkdir(parents=True)
    scratch = home / "cache/scratch"
    scratch.mkdir(parents=True)
    sources = [Path(shutil.copyfile(path, scratch / path.name)) for path in files]
    staged = [Path(shutil.copyfile(path, directory / path.name)) for path in sources]
    shutil.rmtree(scratch)
    for old in sources:
        marker = [("assistant", "MEDIA:" + str(old))]
        assert transcript.file_for_digest(marker, transcript._digest(old), roots) is None
    raw = "\n".join("MEDIA:" + str(path) for path in staged)
    extracted, _ = BasePlatformAdapter.extract_media(raw)
    assert [Path(path) for path, _ in extracted] == staged
    row = APIServerAdapter._message_response(dict(id=1, role="assistant", content=raw))
    refs = transcript.project_timeline_message(row, roots)["media"]
    assert [ref["kind"] for ref in refs] == ["image", "image", "video"]
    bodies = [(row["role"], transcript.content_text(row["content"]))]

    class Endpoint(H):
        def do_GET(self):
            file = transcript.file_for_digest(bodies, self.path[1:], roots)
            if file is None:
                return self.send_error(404)
            self._send_ranged(file, transcript._mime(file))

        do_HEAD = do_GET

    with HTTPServer(("127.0.0.1", 0), Endpoint) as server:
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            for path, ref in zip(files, refs):
                conn = http.client.HTTPConnection(*server.server_address)
                for header in ({}, {"Range": "bytes=0-99999999"}, {"Range": "bytes=-16"}):
                    conn.request("GET", "/" + ref["digest"], headers=header)
                    response = conn.getresponse()
                    assert response.status == (206 if header else 200)
                    assert response.read() == (path.read_bytes()[-16:] if "-16" in header.get("Range", "") else path.read_bytes())
                conn.request("HEAD", "/" + ref["digest"])
                response = conn.getresponse()
                assert response.status == 200 and int(response.getheader("Content-Length")) == ref["size"]
                assert response.read() == b""
                conn.close()
                print(ref["name"], ref["mime"], ref["size"], "bytes, whole and ranged reads match")
            assert transcript.file_for_digest([], refs[0]["digest"], roots) is None
            assert transcript.safe_file(str(files[0]), roots) is None
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        probe([Path(arg).resolve() for arg in sys.argv[1:]], Path(tmp).resolve())
