#!/usr/bin/env python3
"""Isolated S3 worker for SoccerShots. Does not modify the shared model service."""

from __future__ import annotations

import base64
from datetime import datetime, timezone
import hashlib
import json
import os
import re
import shutil
import threading
import subprocess
import tempfile
import time
import uuid
import urllib.error
import urllib.request
from pathlib import Path

BUCKET = os.environ.get("SOCCERSHOTS_S3_BUCKET", "").strip()
REGION = os.environ.get("SOCCERSHOTS_AWS_REGION", "").strip()
INPUT_PREFIX = os.environ.get("SOCCERSHOTS_INPUT_PREFIX", "").strip("/")
RESULT_PREFIX = os.environ.get("SOCCERSHOTS_RESULT_PREFIX", "").strip("/")
INPUT_PREFIX = f"{INPUT_PREFIX}/" if INPUT_PREFIX else ""
RESULT_PREFIX = f"{RESULT_PREFIX}/" if RESULT_PREFIX else ""
MODEL_URL = os.environ.get("SOCCERSHOTS_MODEL_API_URL", "")
CONTROL_URL = os.environ.get("SOCCERSHOTS_CONTROL_API_URL", "").rstrip("/") + "/control/jobs/"
MODEL_TOKEN_FILE = Path(os.environ.get("SOCCERSHOTS_MODEL_TOKEN_FILE", ""))
CONTROL_TOKEN_FILE = Path(os.environ.get("SOCCERSHOTS_CONTROL_TOKEN_FILE", ""))
SCRATCH = Path(os.environ.get("SOCCERSHOTS_SCRATCH", ""))
POLL_SECONDS = 8
JOB_RE = re.compile(r"^[0-9a-fA-F-]{36}$")
AWS_CLI = shutil.which("aws") or "/usr/bin/aws"


def validate_configuration() -> None:
    required = {
        "SOCCERSHOTS_S3_BUCKET": BUCKET,
        "SOCCERSHOTS_AWS_REGION": REGION,
        "SOCCERSHOTS_INPUT_PREFIX": INPUT_PREFIX.strip("/"),
        "SOCCERSHOTS_RESULT_PREFIX": RESULT_PREFIX.strip("/"),
    }
    missing = [name for name, value in required.items() if not value]
    for name, path in (("SOCCERSHOTS_MODEL_TOKEN_FILE", MODEL_TOKEN_FILE),
                       ("SOCCERSHOTS_CONTROL_TOKEN_FILE", CONTROL_TOKEN_FILE),
                       ("SOCCERSHOTS_SCRATCH", SCRATCH)):
        if not str(path) or not path.is_absolute():
            missing.append(name)
    for name, path in (("SOCCERSHOTS_MODEL_TOKEN_FILE", MODEL_TOKEN_FILE),
                       ("SOCCERSHOTS_CONTROL_TOKEN_FILE", CONTROL_TOKEN_FILE)):
        if path.is_absolute() and (not path.is_file() or not os.access(path, os.R_OK)):
            missing.append(name + " (file must be readable by the worker)")
    if SCRATCH.is_absolute() and (not SCRATCH.is_dir() or not os.access(SCRATCH, os.W_OK)):
        missing.append("SOCCERSHOTS_SCRATCH (directory must be writable by the worker)")
    if not MODEL_URL.startswith("http://127.0.0.1:"):
        missing.append("SOCCERSHOTS_MODEL_API_URL (must use loopback)")
    if not CONTROL_URL.startswith("http://127.0.0.1:"):
        missing.append("SOCCERSHOTS_CONTROL_API_URL (must use loopback)")
    if missing:
        raise RuntimeError("Missing or invalid worker settings: " + ", ".join(missing))


def aws(*args: str) -> bytes:
    proc = subprocess.run(
        [AWS_CLI, *args, "--region", REGION, "--no-cli-pager"],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    return proc.stdout


def s3_get(key: str, dest: Path) -> None:
    aws("s3", "cp", f"s3://{BUCKET}/{key}", str(dest), "--only-show-errors")


def s3_put(key: str, data: bytes, content_type: str = "application/json") -> None:
    with tempfile.NamedTemporaryFile(prefix="ss-result-", delete=False) as f:
        f.write(data)
        path = Path(f.name)
    try:
        aws("s3", "cp", str(path), f"s3://{BUCKET}/{key}", "--content-type", content_type, "--only-show-errors")
    finally:
        path.unlink(missing_ok=True)


def s3_exists(key: str) -> bool:
    proc = subprocess.run(
        [AWS_CLI, "s3api", "head-object", "--bucket", BUCKET, "--key", key,
         "--region", REGION, "--no-cli-pager"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    return proc.returncode == 0


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(4 * 1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def json_bytes(value: object) -> bytes:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()


def write_status(job_id: str, state: str, complete: int, total: int, message: str = "") -> None:
    value = {"schemaVersion": 1, "application": "soccershots", "jobID": job_id,
             "state": state, "completed": complete, "total": total, "message": message}
    s3_put(f"{RESULT_PREFIX}{job_id}/status.json", json_bytes(value))


def write_diagnostic(job_id: str, phase: str, severity: str, attempt: int, message: str) -> None:
    """Persist a bounded SoccerShots-only worker error under this job's S3 prefix."""
    value = {
        "schemaVersion": 1,
        "application": "soccershots",
        "jobID": job_id,
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "severity": severity,
        "phase": phase[:80],
        "retry": attempt,
        "message": message[:1200],
    }
    key = f"{RESULT_PREFIX}{job_id}/client-diagnostics/{uuid.uuid4().hex}.json"
    s3_put(key, json_bytes(value))


def activity(job_id: str, state: str, progress: bool = True) -> None:
    token = CONTROL_TOKEN_FILE.read_text().strip()
    body = json_bytes({"application": "soccershots", "state": state, "progress": progress})
    req = urllib.request.Request(
        CONTROL_URL + job_id, data=body, method="PUT",
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=5) as response:
        if response.status not in (200, 201, 202, 204):
            raise RuntimeError(f"activity ledger returned HTTP {response.status}")


def clear_activity(job_id: str) -> None:
    token = CONTROL_TOKEN_FILE.read_text().strip()
    req = urllib.request.Request(
        CONTROL_URL + job_id, method="DELETE",
        headers={"Authorization": f"Bearer {token}"},
    )
    with urllib.request.urlopen(req, timeout=5) as response:
        if response.status not in (200, 202, 204, 404):
            raise RuntimeError(f"activity ledger delete returned HTTP {response.status}")


def invoke_model(prompt: str, image_path: Path, settings: dict[str, str]) -> tuple[str, float]:
    token = MODEL_TOKEN_FILE.read_text().strip()
    image_b64 = base64.b64encode(image_path.read_bytes()).decode("ascii")
    body = {
        "model": "qwen3.5-35b-a3b-video",
        "temperature": float(settings.get("temperature", "0")),
        "reasoning_effort": settings.get("reasoning_effort", "none"),
        "max_tokens": int(settings.get("max_tokens", "900")),
        "messages": [{"role": "user", "content": [
            {"type": "text", "text": prompt},
            {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{image_b64}"}},
        ]}],
    }
    request = urllib.request.Request(
        MODEL_URL, data=json_bytes(body), method="POST",
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    start = time.monotonic()
    with urllib.request.urlopen(request, timeout=600) as response:
        result = json.loads(response.read())
    content = result["choices"][0]["message"]["content"]
    if not isinstance(content, str) or not content.strip():
        raise RuntimeError("model returned empty completion")
    return content, time.monotonic() - start


def list_manifests() -> list[str]:
    output = aws("s3api", "list-objects-v2", "--bucket", BUCKET,
                 "--prefix", INPUT_PREFIX, "--query", "Contents[?ends_with(Key, 'manifest.json')].Key", "--output", "json")
    return json.loads(output or b"[]") or []


def load_manifest(job_id: str, manifest_key: str) -> dict:
    expected = f"{INPUT_PREFIX}{job_id}/manifest.json"
    if manifest_key != expected:
        raise ValueError("manifest key does not match its job identifier")
    tmp = SCRATCH / f"{job_id}-manifest.json"
    s3_get(manifest_key, tmp)
    try:
        manifest = json.loads(tmp.read_text())
    finally:
        tmp.unlink(missing_ok=True)
    if (manifest.get("schemaVersion") != 1 or manifest.get("application") != "soccershots"
            or manifest.get("jobID") != job_id or not isinstance(manifest.get("items"), list)
            or manifest.get("modelID") != "qwen3.5-35b-a3b-video"
            or not isinstance(manifest.get("prompt"), str) or not manifest["prompt"].strip()
            or not isinstance(manifest.get("settings"), dict)
            or not isinstance(manifest.get("promptVersion"), str)):
        raise ValueError("manifest schema, app, job, or model is unsupported")
    seen: set[str] = set()
    root = f"{INPUT_PREFIX}{job_id}/"
    for item in manifest["items"]:
        item_id = item.get("itemID", "")
        if (not re.fullmatch(r"[0-9]{5}-[0-9a-f]{16}", item_id) or item_id in seen
                or not item.get("filename") or not item.get("originalKey", "").startswith(root + "originals/")
                or not item.get("imageKey", "").startswith(root + "prepared/")
                or item.get("originalContentType") != "application/octet-stream"
                   and not item.get("originalContentType", "").startswith("image/")
                or item.get("imageContentType") != "image/jpeg"
                or not re.fullmatch(r"[0-9a-f]{64}", item.get("originalSHA256", ""))
                or not re.fullmatch(r"[0-9a-f]{64}", item.get("imageSHA256", ""))
                or not isinstance(item.get("originalBytes"), int) or item["originalBytes"] < 0
                or not isinstance(item.get("imageBytes"), int) or item["imageBytes"] <= 0):
            raise ValueError("manifest contains an invalid item or object key")
        seen.add(item_id)
    if not seen:
        raise ValueError("manifest contains no photos")
    return manifest


class ActivityHeartbeat:
    """Keeps the existing watchdog informed while a long batch is active."""

    def __init__(self, job_id: str) -> None:
        self.job_id = job_id
        self.stop_event = threading.Event()
        self.thread = threading.Thread(target=self._run, name="soccershots-ledger-heartbeat", daemon=True)

    def __enter__(self) -> "ActivityHeartbeat":
        self.thread.start()
        return self

    def __exit__(self, *_: object) -> None:
        self.stop_event.set()
        self.thread.join(timeout=2)

    def _run(self) -> None:
        while not self.stop_event.wait(60):
            try:
                activity(self.job_id, "running")
            except Exception as exc:
                print(f"SoccerShots activity heartbeat failed: {type(exc).__name__}: {exc}", flush=True)


def process_job(job_id: str, manifest_key: str) -> None:
    SCRATCH.mkdir(parents=True, exist_ok=True)
    result_root = f"{RESULT_PREFIX}{job_id}/"
    result_manifest_key = result_root + "manifest.json"
    if s3_exists(result_manifest_key):
        return  # Idempotent replay: never run a completed manifest a second time.
    manifest = load_manifest(job_id, manifest_key)
    items = manifest["items"]
    # Validate and stage the complete manifest before making any inference calls.
    job_dir = SCRATCH / job_id
    job_dir.mkdir(parents=True, exist_ok=True)
    # The shared watchdog recognizes the existing active state names; keep its
    # ledger at running while the S3 status document reports download progress.
    activity(job_id, "running")
    heartbeat = ActivityHeartbeat(job_id)
    with heartbeat:
        write_status(job_id, "downloading", 0, len(items), "Downloading and validating complete batch")
        staged: list[tuple[dict, Path]] = []
        for position, item in enumerate(items, start=1):
            original_path = job_dir / (item["itemID"] + ".original")
            s3_get(item["originalKey"], original_path)
            if original_path.stat().st_size != item["originalBytes"] or sha256_file(original_path) != item["originalSHA256"]:
                raise ValueError(f"original size or SHA-256 mismatch: {item['filename']}")
            path = job_dir / (item["itemID"] + ".jpg")
            s3_get(item["imageKey"], path)
            if path.stat().st_size != item["imageBytes"] or sha256_file(path) != item["imageSHA256"]:
                raise ValueError(f"prepared image size or SHA-256 mismatch: {item['filename']}")
            staged.append((item, path))
            original_path.unlink(missing_ok=True)
            write_status(job_id, "downloading", position, len(items), f"Verified {position} of {len(items)} photos")

        activity(job_id, "running")
        write_status(job_id, "running", 0, len(items), "Scoring prepared images")
        output_items: list[dict] = []
        staged_results: list[tuple[str, bytes]] = []
        errors: list[str] = []
        for index, (item, path) in enumerate(staged, start=1):
            try:
                result_path = job_dir / (item["itemID"] + ".result")
                previous = None
                if result_path.exists():
                    try:
                        prior_data = result_path.read_bytes()
                        candidate = json.loads(prior_data)
                        if (candidate.get("application") == "soccershots" and candidate.get("jobID") == job_id
                                and candidate.get("itemID") == item["itemID"]
                                and candidate.get("sourceSHA256") == item["imageSHA256"]
                                and candidate.get("filename") == item["filename"]):
                            previous = prior_data
                    except Exception:
                        result_path.unlink(missing_ok=True)
                if previous is None:
                    raw, duration = invoke_model(manifest["prompt"], path, manifest.get("settings", {}))
                    value = {
                        "schemaVersion": 1, "application": "soccershots", "jobID": job_id,
                        "itemID": item["itemID"], "filename": item["filename"],
                        "sourceSHA256": item["imageSHA256"], "rawCompletion": raw,
                        "inferenceSeconds": duration,
                    }
                    data = json_bytes(value)
                    result_path.write_bytes(data)
                else:
                    data = previous
                result_key = f"{result_root}items/{item['itemID']}.json"
                staged_results.append((result_key, data))
                output_items.append({
                    "itemID": item["itemID"], "filename": item["filename"],
                    "sourceSHA256": item["imageSHA256"], "resultKey": result_key,
                    "resultSHA256": hashlib.sha256(data).hexdigest(), "resultBytes": len(data),
                })
            except Exception as exc:  # Preserve per-item failures and finish the batch.
                errors.append(f"{item.get('filename', item.get('itemID'))}: {type(exc).__name__}: {exc}")
            write_status(job_id, "running", index, len(items), f"Processed {index} of {len(items)}")
            activity(job_id, "running")

        activity(job_id, "packaging")
        write_status(job_id, "packaging", len(items), len(items), "Publishing per-photo results and result manifest")
        for result_key, result_data in staged_results:
            s3_put(result_key, result_data)
        state = "result_ready" if not errors else "failed"
        result_manifest = {
            "schemaVersion": 1, "application": "soccershots", "jobID": job_id,
            "state": state, "items": output_items, "errors": errors,
        }
        # This manifest is written last, so the Mac never mistakes a partial result set for complete.
        s3_put(result_manifest_key, json_bytes(result_manifest))
        write_status(job_id, state, len(output_items), len(items), "; ".join(errors[:4]))
        activity(job_id, "result_ready")
    shutil_rmtree(job_dir)


def restore_published_status(job_id: str) -> None:
    """Repair status/ledger after a restart between result publish and status."""
    key = f"{RESULT_PREFIX}{job_id}/manifest.json"
    tmp = SCRATCH / f"{job_id}-published-manifest.json"
    s3_get(key, tmp)
    try:
        manifest = json.loads(tmp.read_text())
    finally:
        tmp.unlink(missing_ok=True)
    state = manifest.get("state")
    items = manifest.get("items")
    if (manifest.get("schemaVersion") != 1 or manifest.get("application") != "soccershots"
            or manifest.get("jobID") != job_id or state not in ("result_ready", "failed")
            or not isinstance(items, list)):
        raise ValueError("published result manifest did not validate during recovery")
    write_status(job_id, state, len(items), len(items), "Recovered published batch result")
    activity(job_id, state)


def shutil_rmtree(path: Path) -> None:
    import shutil
    shutil.rmtree(path, ignore_errors=True)


def main() -> None:
    validate_configuration()
    attempts: dict[str, int] = {}
    published_jobs: set[str] = set()
    while True:
        try:
            for key in list_manifests():
                match = re.fullmatch(re.escape(INPUT_PREFIX) + r"([0-9a-fA-F-]{36})/manifest\.json", key)
                if not match:
                    continue
                job_id = match.group(1)
                if not JOB_RE.fullmatch(job_id):
                    continue
                ack_key = f"{RESULT_PREFIX}{job_id}/acknowledged.json"
                if s3_exists(ack_key):
                    activity(job_id, "acknowledged")
                    clear_activity(job_id)
                    write_status(job_id, "acknowledged", 0, 0, "Local SoccerShots save confirmed")
                    continue
                if s3_exists(f"{RESULT_PREFIX}{job_id}/manifest.json"):
                    if job_id not in published_jobs:
                        restore_published_status(job_id)
                        published_jobs.add(job_id)
                    continue
                try:
                    process_job(job_id, key)
                    if s3_exists(f"{RESULT_PREFIX}{job_id}/manifest.json"):
                        published_jobs.add(job_id)
                except Exception as exc:
                    try:
                        attempt = attempts.get(job_id, 0) + 1
                        attempts[job_id] = attempt
                        description = f"Attempt {attempt}/3: {type(exc).__name__}: {exc}"
                        write_status(job_id, "running" if attempt < 3 else "failed", 0, 0, description)
                        activity(job_id, "running" if attempt < 3 else "failed")
                        try:
                            write_diagnostic(job_id, "worker", "error" if attempt >= 3 else "warning", attempt, description)
                        except Exception as diagnostic_exc:
                            print(f"SoccerShots diagnostic upload failed for {job_id}: {type(diagnostic_exc).__name__}: {diagnostic_exc}", flush=True)
                        if attempt >= 3:
                            failure = {
                                "schemaVersion": 1, "application": "soccershots", "jobID": job_id,
                                "state": "failed", "items": [], "errors": [description],
                            }
                            s3_put(f"{RESULT_PREFIX}{job_id}/manifest.json", json_bytes(failure))
                    except Exception:
                        pass
                    print(f"SoccerShots job {job_id} failed: {type(exc).__name__}: {exc}", flush=True)
        except Exception as exc:
            print(f"SoccerShots worker poll failed: {type(exc).__name__}: {exc}", flush=True)
        time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    main()
