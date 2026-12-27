"""Offline worker checks. Run with Python Playwright and Chromium.

STUDIO_BROWSER overrides the Chromium binary. STUDIO_HTML selects a standalone
HTML release instead of docs/index.html. WAV input uses only the standard library.
"""

from io import BytesIO
import json
import os
from pathlib import Path
import struct
from tempfile import TemporaryDirectory
import wave
from zipfile import ZipFile

from playwright.sync_api import expect, sync_playwright


HTML = Path(os.getenv("STUDIO_HTML", Path(__file__).resolve().parents[1] / "docs/index.html"))

# Delay real results at the message boundary. Three different workers must
# finish before Studio receives even one result. This needs no timing sleeps
# or assumptions about CPU speed, and exercises the actual encoder in each job.
PROBE = """
const pending = new Map(), busy = new Set();
window.probe = {
  hold: false, peak: 0, completed: 0,
  release() {
    this.hold = false;
    const results = [...pending].reverse();
    pending.clear();
    delete document.documentElement.dataset.held;
    for (const [w, data] of results) w.dispatchEvent(new MessageEvent("message", {data}));
  }
};
window.Worker = class extends Worker {
  constructor(...args) {
    super(...args);
    this.addEventListener("message", e => {
      if (!e.data?.wave || !e.data.data) return;
      if (probe.hold) {
        pending.set(this, e.data);
        document.documentElement.dataset.held = pending.size;
        e.stopImmediatePropagation();
      } else {
        busy.delete(this);
        probe.completed++;
      }
    });
  }
  postMessage(...args) {
    busy.add(this);
    probe.peak = Math.max(probe.peak, busy.size);
    super.postMessage(...args);
  }
  terminate() {
    pending.delete(this);
    busy.delete(this);
    super.terminate();
  }
};
"""

BLOCK_WORKERS = """
window.attempts = 0;
window.Worker = class {
  constructor() {
    window.attempts++;
    throw new DOMException("Worker blocked for test", "SecurityError");
  }
};
"""


def fixture(folder, number):
    path = folder / f"Artist - Track {number}.wav"
    period = 48 * number
    tone = b"".join(struct.pack("<h", i * 30000 // period - 15000) for i in range(period))
    with wave.open(str(path), "wb") as output:
        output.setparams((1, 2, 48000, 0, "NONE", ""))
        output.writeframes(tone * 1000)
    return path


def export(page, expected, rate):
    button = page.locator("#export")
    expect(button).to_be_enabled(timeout=15000)
    with page.expect_download() as event:
        button.click()
    data = event.value.path().read_bytes()
    with ZipFile(BytesIO(data)) as archive:
        assert archive.testzip() is None
        paths = [p for p in archive.namelist() if p.endswith("/metadata.json")]
        songs = [json.loads(archive.read(p)) for p in paths]
        assert [s["title"] for s in songs] == [f"Track {n}" for n in expected]
        for n, song, path in zip(expected, songs, paths):
            assert song["sampleRate"] == rate and song["samples"] == rate * n
            assert len(archive.read(path.replace("metadata.json", "0001.dfpwm"))) == rate * n // 8
    return data


def check(browser, files):
    errors = []

    def open_studio(threads, script=PROBE):
        page = browser.new_page(offline=True, accept_downloads=True)
        page.on("pageerror", lambda error: errors.append(str(error)))
        page.add_init_script(script)
        page.goto(HTML.resolve().as_uri())
        page.select_option("#threads", str(threads))
        return page

    page = open_studio(1)
    page.set_input_files("#files", files)
    serial = export(page, [1, 2, 3, 4], 48000)
    assert page.evaluate("probe.peak === 1 && probe.completed === 4")
    page.select_option("#threads", "2")
    expect(page.locator("#export")).to_be_enabled()
    assert page.evaluate("probe.completed === 4")
    page.close()

    page = open_studio(3)

    def pause_batch():
        page.evaluate("probe.hold = true")
        page.set_input_files("#files", files)
        expect(page.locator("html")).to_have_attribute("data-held", "3", timeout=15000)
        assert page.evaluate("probe.peak === 3")
        expect(page.locator("#export")).to_be_disabled()

    pause_batch()
    page.evaluate("probe.release()")
    assert export(page, [1, 2, 3, 4], 48000) == serial
    page.click("#clear")

    pause_batch()
    page.locator("#tracks .del").first.click()
    page.locator(".rates label").first.click()
    page.select_option("#threads", "2")
    page.evaluate("probe.release()")
    export(page, [2, 3, 4], 12000)
    page.click("#clear")

    page.select_option("#threads", "3")
    pause_batch()
    page.click("#clear")
    page.evaluate("probe.release()")
    expect(page.locator("#tracks .track")).to_have_count(0)
    expect(page.locator("#export")).to_be_disabled()
    page.set_input_files("#files", files[-1])
    export(page, [4], 12000)
    page.close()

    page = open_studio(3, BLOCK_WORKERS)
    page.set_input_files("#files", files)
    assert export(page, [1, 2, 3, 4], 48000) == serial
    assert page.evaluate("window.attempts > 0")
    page.close()
    assert not errors, errors


if __name__ == "__main__":
    with TemporaryDirectory() as directory, sync_playwright() as playwright:
        files = [fixture(Path(directory), n) for n in range(1, 5)]
        browser = playwright.chromium.launch(executable_path=os.getenv("STUDIO_BROWSER"))
        try:
            check(browser, files)
        finally:
            browser.close()
    print("Concurrent workers, repeatable ZIPs, live edits, clearing and fallback passed.")
