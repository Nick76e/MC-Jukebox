"""Optional checks using Python Playwright, Chromium with AAC, and FFmpeg 5.1+ with libmp3lame.

Run python tests/studio_smoke.py or set STUDIO_BROWSER to a Chromium executable.
All generated audio and ZIPs stay in a temporary directory.
"""

from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile
import os
import subprocess
import sys

from playwright.sync_api import expect, sync_playwright

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from tools.catalog import build_catalog


def ffmpeg(*args):
    subprocess.run(["ffmpeg", "-loglevel", "error", "-nostdin", *args], check=True)


def export(page, destination):
    with page.expect_download() as event:
        page.locator("#export").click()
    target = destination.with_suffix(".zip")
    event.value.save_as(target)
    with ZipFile(target) as archive:
        assert archive.testzip() is None
        assert all(n.startswith("Songs/") and ".." not in n for n in archive.namelist())
        archive.extractall(destination)
    return build_catalog(destination)["songs"]


def check(page, folder):
    errors = []
    page.on("pageerror", lambda e: errors.append(str(e)))
    page.goto((ROOT / "docs/index.html").as_uri())
    button = page.locator("#export")
    expect(button).to_be_disabled()
    accepted = page.locator("#files").get_attribute("accept").lower().split(",")
    assert {".mp3", "audio/mpeg"} <= {entry.strip() for entry in accepted}

    # The first stream crosses a part boundary. Byte-for-byte comparison also
    # checks predictor continuity and the low-bit-first packing order.
    page.locator(".switch").click()
    page.set_input_files("#files", [
        folder / "Test - Long.wav", folder / "Stereo - Medium.MP3", folder / "Short.mp4"
    ])
    expect(button).to_be_enabled(timeout=15000)
    expect(page.locator(".title").first).to_have_value("Long")
    expect(page.locator(".author").first).to_have_value("Test")
    page.locator(".title").last.fill("Short / 音楽")
    page.locator(".author").last.fill("Écho")
    long, mp3, short = export(page, folder / "raw")
    assert long["sampleRate"] == 48000 and long["parts"] == 2
    assert long["duration"] == 128.25
    assert mp3["title"] == "Medium" and mp3["author"] == "Stereo"
    assert mp3["sampleRate"] == 48000 and mp3["parts"] == 1
    assert abs(mp3["duration"] - 4.5) < 0.1
    assert short["title"] == "Short / 音楽" and short["author"] == "Écho"
    assert abs(short["duration"] - 3) < 0.1
    parts = sorted((folder / "raw/Songs" / long["id"]).glob("*.dfpwm"))
    assert b"".join(p.read_bytes() for p in parts) == (folder / "ref.dfpwm").read_bytes()

    for play in (page.locator(".play").first, page.locator(".play").nth(1)):
        play.click()
        expect(play).to_have_attribute("aria-label", "Stop preview")
        play.click()
        expect(play).to_have_attribute("aria-label", "Preview audio")
    page.locator("#compression").select_option("0.5")
    capped = export(page, folder / "capped")
    assert [s["sampleRate"] for s in capped] == [24000, 48000, 48000]
    page.locator("#compression").select_option("custom")
    page.locator("#target").fill("0.01")
    expect(page.locator(".invalid .status")).to_contain_text("Raise the size limit")
    expect(button).to_be_disabled()
    page.locator("#target").fill("0.275")
    assert export(page, folder / "custom")[0]["sampleRate"] == 16000

    page.locator(".rates label").first.click()
    page.locator(".title").last.fill("Long")
    page.locator(".author").last.fill("Test")
    duplicate = export(page, folder / "duplicate")
    assert len(duplicate) == 3 and len({s["id"] for s in duplicate}) == 3
    assert all(s["sampleRate"] == 12000 for s in duplicate)

    page.locator(".title").first.fill("  ")
    expect(button).to_be_disabled()
    page.locator("#clear").click()
    page.set_input_files("#files", [folder / "Bad.wav", folder / "Short.mp4"])
    expect(page.locator(".invalid .status")).to_contain_text("Can't read audio")
    expect(button).to_be_disabled()
    page.locator(".invalid .del").click()
    expect(button).to_be_enabled()
    assert not errors, errors


if __name__ == "__main__":
    with TemporaryDirectory() as temp, sync_playwright() as pw:
        workspace = Path(temp)
        ffmpeg("-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=128.25",
               "-c:a", "pcm_u8", workspace / "Test - Long.wav")
        ffmpeg("-i", workspace / "Test - Long.wav", "-c:a", "dfpwm", workspace / "ref.dfpwm")
        ffmpeg("-f", "lavfi", "-i", "sine=frequency=880:sample_rate=44100:duration=4.5",
               "-ac", "2", "-c:a", "libmp3lame", "-q:a", "2", workspace / "Stereo - Medium.MP3")
        ffmpeg("-f", "lavfi", "-i", "sine=frequency=660:sample_rate=44100:duration=3",
               "-f", "lavfi", "-i", "color=c=black:s=128x128:d=3", "-c:v", "mpeg4",
               "-c:a", "aac", workspace / "Short.mp4")
        (workspace / "Bad.wav").write_bytes(b"invalid")
        browser = pw.chromium.launch(executable_path=os.getenv("STUDIO_BROWSER"))
        try:
            check(browser.new_page(), workspace)
        finally:
            browser.close()
    print("Studio WAV, MP3, MP4, playback, size targets, ZIP and catalog checks passed.")
