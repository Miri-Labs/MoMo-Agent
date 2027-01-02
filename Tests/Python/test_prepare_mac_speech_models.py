from __future__ import annotations

import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch


REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "Native" / "SpeechVendor" / "prepare-mac-speech-models.py"
CATALOG_PATH = (
    REPO_ROOT
    / "Packages"
    / "MoMoMacSpeech"
    / "Sources"
    / "MoMoMacSpeech"
    / "Resources"
    / "mac-speech-coreml-v1.json"
)


def _load_module():
    spec = importlib.util.spec_from_file_location("prepare_mac_speech_models", SCRIPT_PATH)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class PrepareMacSpeechModelsTests(unittest.TestCase):
    def test_pinned_catalog_is_valid_and_complete(self):
        mod = _load_module()
        catalog = mod.load_catalog(CATALOG_PATH)
        self.assertEqual(catalog["identifier"], "momo-mac-speech-coreml-v1")
        self.assertTrue(
            catalog["baseURL"].startswith("https://huggingface.co/xilanhua12138/MoMo-Agent-Mac-Speech-CoreML/resolve/"),
            catalog["baseURL"],
        )
        self.assertEqual(len(catalog["files"]), 39)
        paths = [f["path"] for f in catalog["files"]]
        self.assertIn("SileroVAD/SileroVAD.mlmodelc/weights/weight.bin", paths)
        self.assertIn("ReDimNet2Plus/ReDimNet2Plus.mlmodelc/weights/weight.bin", paths)
        self.assertIn("MOSSCoreML/MOSSAudioEncoder.mlmodelc/weights/weight.bin", paths)
        self.assertIn("MOSSCoreML/MOSSDecoder.mlmodelc/weights/weight.bin", paths)
        self.assertIn("MOSSCoreML/embedding.int8.bin", paths)
        self.assertIn("AudioSetAST/ast_config.json", paths)
        self.assertIn("AudioSetAST/AudioSetAST.mlmodelc/weights/weight.bin", paths)

    def test_hf_endpoint_mirror_override(self):
        mod = _load_module()
        catalog = {
            "baseURL": "https://huggingface.co/xilanhua12138/MoMo-Agent-Mac-Speech-CoreML/resolve/abc123/",
            "fallbackBaseURLs": [
                "https://hf-mirror.com/xilanhua12138/MoMo-Agent-Mac-Speech-CoreML/resolve/abc123",
                "https://huggingface.co/xilanhua12138/MoMo-Agent-Mac-Speech-CoreML/resolve/abc123",
            ],
        }
        expected_default = [
            "https://huggingface.co/xilanhua12138/MoMo-Agent-Mac-Speech-CoreML/resolve/abc123/",
            "https://hf-mirror.com/xilanhua12138/MoMo-Agent-Mac-Speech-CoreML/resolve/abc123/",
        ]
        with patch.dict(os.environ, {"HF_ENDPOINT": "https://mirror-env.example/"}):
            self.assertEqual(
                mod.resolve_base_urls(catalog, None),
                ["https://mirror-env.example/xilanhua12138/MoMo-Agent-Mac-Speech-CoreML/resolve/abc123/"],
            )
            self.assertEqual(
                mod.resolve_base_urls(catalog, "https://custom.example/models"),
                ["https://custom.example/models/"],
            )
        with patch.dict(os.environ, {"HF_ENDPOINT": "   "}):
            self.assertEqual(mod.resolve_base_urls(catalog, None), expected_default)
        with patch.dict(os.environ, {}, clear=False):
            os.environ.pop("HF_ENDPOINT", None)
            self.assertEqual(mod.resolve_base_urls(catalog, None), expected_default)

    def test_download_skip_cached_and_verify_only(self):
        mod = _load_module()
        assets = {
            "SileroVAD/cfg.json": b'{"ok":true}\n',
            "ReDimNet2Plus/w.bin": b"0123456789" * 16,
        }
        hit_counts = {name: 0 for name in assets}

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                return

            def do_GET(self):
                name = self.path.lstrip("/")
                data = assets.get(name)
                if data is None:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                hit_counts[name] += 1
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        try:
            with patch.dict(os.environ, {"NO_PROXY": "*", "no_proxy": "*"}), tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                cat_file = tmp_path / "catalog.json"
                out_dir = tmp_path / "models"
                catalog = {
                    "identifier": "test-mac-speech",
                    "baseURL": f"http://127.0.0.1:{port}/",
                    "files": [
                        {
                            "path": "SileroVAD/cfg.json",
                            "asset": "SileroVAD/cfg.json",
                            "byteCount": len(assets["SileroVAD/cfg.json"]),
                            "sha256": hashlib.sha256(assets["SileroVAD/cfg.json"]).hexdigest(),
                        },
                        {
                            "path": "ReDimNet2Plus/w.bin",
                            "asset": "ReDimNet2Plus/w.bin",
                            "byteCount": len(assets["ReDimNet2Plus/w.bin"]),
                            "sha256": hashlib.sha256(assets["ReDimNet2Plus/w.bin"]).hexdigest(),
                        },
                    ],
                }
                cat_file.write_text(json.dumps(catalog), encoding="utf-8")

                # Before download, --verify-only fails
                rc = mod.main(["--catalog", str(cat_file), "--output-dir", str(out_dir), "--verify-only"])
                self.assertEqual(rc, 1)

                # First download fetches both files and verifies them
                rc = mod.main(["--catalog", str(cat_file), "--output-dir", str(out_dir)])
                self.assertEqual(rc, 0)
                self.assertEqual(hit_counts["SileroVAD/cfg.json"], 1)
                self.assertEqual(hit_counts["ReDimNet2Plus/w.bin"], 1)
                self.assertEqual((out_dir / "SileroVAD/cfg.json").read_bytes(), assets["SileroVAD/cfg.json"])
                self.assertEqual((out_dir / "ReDimNet2Plus/w.bin").read_bytes(), assets["ReDimNet2Plus/w.bin"])

                # --verify-only passes now
                rc = mod.main(["--catalog", str(cat_file), "--output-dir", str(out_dir), "--verify-only"])
                self.assertEqual(rc, 0)

                # Re-running download skips cached files (zero new HTTP requests)
                rc = mod.main(["--catalog", str(cat_file), "--output-dir", str(out_dir)])
                self.assertEqual(rc, 0)
                self.assertEqual(hit_counts["SileroVAD/cfg.json"], 1)
                self.assertEqual(hit_counts["ReDimNet2Plus/w.bin"], 1)

                # Tampering with a file causes --verify-only to fail
                (out_dir / "SileroVAD/cfg.json").write_bytes(b'{"ok":false}')
                rc = mod.main(["--catalog", str(cat_file), "--output-dir", str(out_dir), "--verify-only"])
                self.assertEqual(rc, 1)
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
