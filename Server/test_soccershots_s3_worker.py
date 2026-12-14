import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parent))
import soccershots_s3_worker as worker


def manifest_for(job_id: str, original: bytes, prepared: bytes) -> dict:
    return {
        "schemaVersion": 1,
        "application": "soccershots",
        "jobID": job_id,
        "promptVersion": "evidence-v3",
        "prompt": "Score the visible evidence.",
        "modelID": "qwen3.5-35b-a3b-video",
        "settings": {"temperature": "0", "reasoning_effort": "none", "max_tokens": "900"},
        "items": [{
            "itemID": "00001-0123456789abcdef",
            "filename": "match.CR3",
            "originalKey": f"{worker.INPUT_PREFIX}{job_id}/originals/00001-photo.CR3",
            "originalBytes": len(original),
            "originalContentType": "application/octet-stream",
            "originalSHA256": hashlib.sha256(original).hexdigest(),
            "imageKey": f"{worker.INPUT_PREFIX}{job_id}/prepared/00001-photo.jpg",
            "imageBytes": len(prepared),
            "imageContentType": "image/jpeg",
            "imageSHA256": hashlib.sha256(prepared).hexdigest(),
        }],
    }


class SoccerShotsWorkerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.scratch = Path(self.temp.name)
        self.job_id = "12345678-1234-5678-1234-567812345678"
        self.original = b"camera-original"
        self.prepared = b"prepared-jpeg"
        self.manifest = manifest_for(self.job_id, self.original, self.prepared)

    def configure_worker(self, *, existing_result=False):
        self.enterContext(patch.object(worker, "SCRATCH", self.scratch))
        self.enterContext(patch.object(worker, "s3_exists", return_value=existing_result))
        self.enterContext(patch.object(worker, "load_manifest", return_value=self.manifest))
        self.enterContext(patch.object(worker, "activity"))
        self.enterContext(patch.object(worker, "write_status"))

    def fake_download(self, key: str, destination: Path):
        destination.write_bytes(self.original if "/originals/" in key else self.prepared)

    def test_duplicate_completed_submission_does_not_run_again(self):
        self.configure_worker(existing_result=True)
        with patch.object(worker, "load_manifest") as load, patch.object(worker, "invoke_model") as inference:
            worker.process_job(self.job_id, f"{worker.INPUT_PREFIX}{self.job_id}/manifest.json")
        load.assert_not_called()
        inference.assert_not_called()

    def test_missing_or_corrupt_input_is_rejected_before_inference(self):
        self.configure_worker()
        with patch.object(worker, "s3_get", side_effect=lambda key, path: path.write_bytes(b"corrupt")), \
             patch.object(worker, "invoke_model") as inference:
            with self.assertRaisesRegex(ValueError, "original size or SHA-256 mismatch"):
                worker.process_job(self.job_id, f"{worker.INPUT_PREFIX}{self.job_id}/manifest.json")
        inference.assert_not_called()

    def test_model_unavailable_is_reported_as_failed_job(self):
        self.configure_worker()
        puts = []
        with patch.object(worker, "s3_get", side_effect=self.fake_download), \
             patch.object(worker, "invoke_model", side_effect=OSError("model endpoint unavailable")), \
             patch.object(worker, "s3_put", side_effect=lambda key, data, *_: puts.append((key, json.loads(data)))):
            worker.process_job(self.job_id, f"{worker.INPUT_PREFIX}{self.job_id}/manifest.json")
        result = [value for key, value in puts if key.endswith("/manifest.json")]
        self.assertEqual(result[-1]["state"], "failed")
        self.assertIn("model endpoint unavailable", result[-1]["errors"][0])

    def test_completed_local_item_result_resumes_without_second_inference(self):
        self.configure_worker()
        result_path = self.scratch / self.job_id / "00001-0123456789abcdef.result"
        result_path.parent.mkdir(parents=True)
        result_path.write_text(json.dumps({
            "schemaVersion": 1, "application": "soccershots", "jobID": self.job_id,
            "itemID": "00001-0123456789abcdef", "filename": "match.CR3",
            "sourceSHA256": hashlib.sha256(self.prepared).hexdigest(),
            "rawCompletion": "{}", "inferenceSeconds": 4.2,
        }))
        puts = []
        with patch.object(worker, "s3_get", side_effect=self.fake_download), \
             patch.object(worker, "invoke_model", side_effect=AssertionError("duplicate inference")), \
             patch.object(worker, "s3_put", side_effect=lambda key, data, *_: puts.append((key, json.loads(data)))):
            worker.process_job(self.job_id, f"{worker.INPUT_PREFIX}{self.job_id}/manifest.json")
        self.assertTrue(any(key.endswith("/manifest.json") and value["state"] == "result_ready" for key, value in puts))

    def test_published_result_recovers_status_after_worker_restart(self):
        self.configure_worker()
        result_manifest = {
            "schemaVersion": 1, "application": "soccershots", "jobID": self.job_id,
            "state": "result_ready", "items": [{"itemID": "photo-1"}], "errors": [],
        }
        published = self.scratch / "published.json"
        published.write_text(json.dumps(result_manifest))
        with patch.object(worker, "SCRATCH", self.scratch), \
             patch.object(worker, "s3_get", side_effect=lambda _key, destination: destination.write_bytes(published.read_bytes())), \
             patch.object(worker, "write_status") as status, \
             patch.object(worker, "activity") as ledger:
            worker.restore_published_status(self.job_id)
        status.assert_called_once_with(self.job_id, "result_ready", 1, 1, "Recovered published batch result")
        ledger.assert_called_once_with(self.job_id, "result_ready")


if __name__ == "__main__":
    unittest.main()
