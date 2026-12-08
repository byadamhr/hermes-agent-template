"""Try-On dashboard plugin — backend API routes v3.

Mounted at /api/plugins/tryon/ by the dashboard plugin system.
Features: try-on, gallery, video generation.
"""
from __future__ import annotations

import json
import logging
import os
import subprocess
import tempfile
import time
from pathlib import Path

from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import JSONResponse

log = logging.getLogger(__name__)
router = APIRouter()

# Paths
_TRYON_SCRIPT_CANDIDATES = [
    Path(__file__).parent.parent.parent.parent / "skills" / "creative" / "virtual-tryon" / "scripts" / "tryon.py",
    Path("/root/.hermes/skills/creative/virtual-tryon/scripts/tryon.py"),
    Path("/data/.hermes/skills/creative/virtual-tryon/scripts/tryon.py"),
    Path.home() / ".hermes" / "skills" / "creative" / "virtual-tryon" / "scripts" / "tryon.py",
]
TRYON_SCRIPT = next((p for p in _TRYON_SCRIPT_CANDIDATES if p.exists()), _TRYON_SCRIPT_CANDIDATES[0])

OUTPUT_DIR = Path("/data/media/tryon")
MAX_UPLOAD_SIZE = 20 * 1024 * 1024


# -------------------------------------------------------------------
# Try-On
# -------------------------------------------------------------------

@router.post("/tryon")
async def run_tryon(request: Request):
    """Run virtual try-on on an uploaded garment image."""
    try:
        form = await request.form()
    except Exception as e:
        raise HTTPException(status_code=400, detail=f"Failed to parse form: {e}")

    garment_file = form.get("file")
    if not garment_file:
        raise HTTPException(status_code=400, detail="No garment file uploaded")

    person = str(form.get("person", "female")).strip().lower()
    if person not in ("female", "male", "custom"):
        person = "female"

    views_str = str(form.get("views", "closeup,fullbody")).strip()
    views = [v.strip() for v in views_str.split(",") if v.strip() in ("closeup", "fullbody")]
    if not views:
        views = ["closeup", "fullbody"]

    context = str(form.get("context", "")).strip()

    garment_content = await garment_file.read()
    if len(garment_content) > MAX_UPLOAD_SIZE:
        raise HTTPException(status_code=400, detail="Garment file too large (max 20MB)")

    suffix = Path(garment_file.filename or "garment.jpg").suffix or ".jpg"
    garment_tmp = tempfile.NamedTemporaryFile(suffix=suffix, delete=False)
    garment_tmp.write(garment_content)
    garment_tmp.close()

    person_tmp = None
    try:
        if person == "custom":
            person_file = form.get("person_file")
            if not person_file:
                raise HTTPException(status_code=400, detail="Custom person image required")
            person_content = await person_file.read()
            person_suffix = Path(person_file.filename or "person.jpg").suffix or ".jpg"
            person_tmp = tempfile.NamedTemporaryFile(suffix=person_suffix, delete=False)
            person_tmp.write(person_content)
            person_tmp.close()

        closeup_only = "closeup" in views and "fullbody" not in views
        fullbody_only = "fullbody" in views and "closeup" not in views

        cmd = ["python3", str(TRYON_SCRIPT), "--garment", garment_tmp.name, "--person", person, "--json"]
        if person == "custom" and person_tmp:
            cmd.extend(["--person-image", person_tmp.name])
        if closeup_only:
            cmd.append("--closeup-only")
        elif fullbody_only:
            cmd.append("--fullbody-only")
        if context:
            cmd.extend(["--context", context])

        result = subprocess.run(cmd, capture_output=True, text=True, timeout=120, env={**os.environ})

        if result.returncode != 0:
            raise HTTPException(status_code=500, detail=f"Try-on failed: {result.stderr.strip()}")

        import json
        try:
            output = json.loads(result.stdout)
        except json.JSONDecodeError:
            raise HTTPException(status_code=500, detail="Invalid script output")

        return JSONResponse({"ok": True, "results": output, "person": person, "views": views})

    except subprocess.TimeoutExpired:
        raise HTTPException(status_code=504, detail="Try-on timed out (120s)")
    finally:
        try: os.unlink(garment_tmp.name)
        except OSError: pass
        if person_tmp:
            try: os.unlink(person_tmp.name)
            except OSError: pass


# -------------------------------------------------------------------
# Gallery
# -------------------------------------------------------------------

@router.get("/gallery")
async def list_gallery():
    """List all images and videos in the tryon output folder."""
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)

    # Load index.json for original URLs
    index_path = OUTPUT_DIR / "index.json"
    index = {}
    if index_path.exists():
        try:
            index = json.loads(index_path.read_text())
        except Exception:
            index = {}

    files = []
    for f in sorted(OUTPUT_DIR.iterdir(), reverse=True):
        if f.is_file() and not f.name.startswith("."):
            ext = f.suffix.lower()
            is_image = ext in (".jpg", ".jpeg", ".png", ".webp", ".gif")
            is_video = ext in (".mp4", ".webm", ".mov")
            if is_image or is_video:
                entry = index.get(f.name, {})
                files.append({
                    "name": f.name,
                    "path": str(f),
                    "size": f.stat().st_size,
                    "mtime": f.stat().st_mtime,
                    "is_image": is_image,
                    "is_video": is_video,
                    "url": f"/api/plugins/tryon/file/{f.name}",
                    "original_url": entry.get("original_url"),
                })

    return JSONResponse({"files": files})


@router.get("/file/{filename}")
async def serve_file(filename: str):
    """Serve a file from the tryon output folder."""
    import mimetypes
    from fastapi.responses import FileResponse

    filepath = (OUTPUT_DIR / filename).resolve()
    # Security: ensure it's within OUTPUT_DIR
    if not str(filepath).startswith(str(OUTPUT_DIR.resolve())):
        raise HTTPException(status_code=403, detail="Access denied")
    if not filepath.exists():
        raise HTTPException(status_code=404, detail="File not found")

    mime, _ = mimetypes.guess_type(str(filepath))
    return FileResponse(str(filepath), media_type=mime or "application/octet-stream")


# -------------------------------------------------------------------
# Video Generation
# -------------------------------------------------------------------

@router.post("/video")
async def generate_video(request: Request):
    """Generate a 5s product video from a try-on result image.
    
    Expects JSON: { "image_url": "...", "prompt": "..." }
    """
    try:
        body = await request.json()
    except Exception:
        raise HTTPException(status_code=400, detail="Invalid JSON body")

    image_url = body.get("image_url")
    if not image_url:
        raise HTTPException(status_code=400, detail="image_url required")

    prompt = body.get("prompt", "Slow cinematic pan around the person wearing the garment, studio lighting, product showcase")

    # If image_url is a local path or relative URL, try to get original URL from index.json first
    if image_url and not image_url.startswith("http"):
        # Try to find original_url from index.json
        original_url = None
        if "/api/plugins/tryon/file/" in image_url:
            filename = image_url.split("/api/plugins/tryon/file/")[-1]
            index_path = OUTPUT_DIR / "index.json"
            if index_path.exists():
                try:
                    index = json.loads(index_path.read_text())
                    entry = index.get(filename, {})
                    original_url = entry.get("original_url")
                except Exception:
                    pass

        if original_url and original_url.startswith("http"):
            image_url = original_url
        else:
            # Fallback to base64 conversion
            import base64, mimetypes
            local_path = image_url
            if "/api/plugins/tryon/file/" in image_url:
                filename = image_url.split("/api/plugins/tryon/file/")[-1]
                local_path = str(OUTPUT_DIR / filename)
            elif image_url.startswith("/"):
                local_path = image_url

            if os.path.exists(local_path):
                mime, _ = mimetypes.guess_type(local_path)
                mime = mime or "image/jpeg"
                with open(local_path, "rb") as f:
                    data = base64.b64encode(f.read()).decode()
                image_url = f"data:{mime};base64,{data}"
            else:
                raise HTTPException(status_code=400, detail=f"Image file not found: {local_path}")

    # Get FAL key
    fal_key = os.environ.get("FAL_KEY")
    if not fal_key:
        try:
            import sys
            sys.path.insert(0, '/opt/hermes-agent')
            from agent.credential_pool import load_pool
            pool = load_pool('fal')
            if pool and pool.has_credentials():
                entry = pool.peek()
                fal_key = entry.runtime_api_key or entry.api_key
        except Exception:
            pass

    if not fal_key:
        raise HTTPException(status_code=500, detail="FAL_KEY not found")

    import requests as req

    # Select model endpoint
    model = body.get("model", "ltx")
    if model == "cosmos":
        endpoint = "https://fal.run/nvidia/cosmos-3-super/image-to-video"
    else:
        endpoint = "https://fal.run/fal-ai/ltx-2.3-quality/image-to-video"

    # Call fal.ai video API
    headers = {"Authorization": f"Key {fal_key}", "Content-Type": "application/json"}

    if model == "cosmos":
        payload = {"image_url": image_url, "prompt": prompt, "image_size": "portrait_16_9"}
    else:
        payload = {
            "image_url": image_url,
            "prompt": prompt,
            "num_frames": 120,  # 5 seconds at 24fps
            "resolution": "portrait_16_9",
            "generate_audio": True,
        }

    import asyncio
    import functools

    # Run the blocking HTTP call in a thread pool to avoid blocking the event loop
    loop = asyncio.get_event_loop()
    try:
        resp = await loop.run_in_executor(
            None,
            functools.partial(req.post, endpoint, headers=headers, json=payload, timeout=300)
        )
    except req.Timeout:
        raise HTTPException(status_code=504, detail="Video generation timed out (300s)")

    if resp.status_code != 200:
        raise HTTPException(status_code=500, detail=f"Video API error: {resp.text[:200]}")

    data = resp.json()
    video_info = data.get("video", {})
    video_url = video_info.get("url")

    if not video_url:
        raise HTTPException(status_code=500, detail="No video URL in response")

    # Download and save to tryon folder
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    ts = time.strftime("%Y%m%d_%H%M%S")
    model_tag = "cosmos" if model == "cosmos" else "ltx"
    video_filename = f"{ts}_{model_tag}_video.mp4"
    video_path = OUTPUT_DIR / video_filename

    try:
        video_resp = await loop.run_in_executor(
            None,
            functools.partial(req.get, video_url, timeout=120)
        )
        video_resp.raise_for_status()
        video_path.write_bytes(video_resp.content)
        log.info("Video saved: %s (%d bytes)", video_path, len(video_resp.content))
    except Exception as e:
        log.error("Failed to save video locally: %s", e)
        # Still return the URL even if save failed

    return JSONResponse({
        "ok": True,
        "video_url": video_url,
        "local_path": str(video_path),
        "filename": video_filename,
        "model": model_tag,
        "seed": data.get("seed"),
    })


# -------------------------------------------------------------------
# Status
# -------------------------------------------------------------------

@router.get("/status")
async def status():
    """Check plugin status."""
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    file_count = len([f for f in OUTPUT_DIR.iterdir() if f.is_file() and not f.name.startswith(".")])
    return JSONResponse({
        "script_exists": TRYON_SCRIPT.exists(),
        "output_dir": str(OUTPUT_DIR),
        "file_count": file_count,
    })
