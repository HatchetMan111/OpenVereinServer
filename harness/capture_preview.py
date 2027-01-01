#!/usr/bin/env python3
"""Erzeugt docs/preview.png (1440x900) und docs/preview-mobile.png (390x844 CSS-px) aus der laufenden Instanz.

Voraussetzung: Demo-Verein geladen (fiktive Daten):
  pct exec <CTID> -- su -s /bin/bash openverein -c \
    'cd /opt/openverein/app && /usr/bin/node --env-file=/opt/openverein/.env src/server/demo/seed-cli.ts'

Aufruf:
  BASE_URL=http://<CT-IP>:3300 python3 harness/capture_preview.py
  # optional OV_EMAIL/OV_PASSWORD/OUT_DIR
"""
import os
import sys
from pathlib import Path

from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:3300").rstrip("/")
OUT = Path(os.environ.get("OUT_DIR", "docs"))
EMAIL = os.environ.get("OV_EMAIL", "demo@openverein.example")
PASSWORD = os.environ.get("OV_PASSWORD", "verein-demo-2026")


def login(page):
    page.goto(BASE + "/anmelden", wait_until="domcontentloaded", timeout=120000)
    try:
        page.wait_for_load_state("networkidle", timeout=8000)
    except Exception:  # noqa: BLE001
        pass
    page.fill("input[name='email']", EMAIL)
    page.fill("input[name='password']", PASSWORD)
    page.get_by_role("button", name="Anmelden", exact=True).click()
    page.wait_for_url(lambda u: "/anmelden" not in u, timeout=60000)
    try:
        page.wait_for_load_state("networkidle", timeout=8000)
    except Exception:  # noqa: BLE001
        pass
    page.wait_for_timeout(1200)
    page.locator("h1").first.wait_for(timeout=30000)


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    with sync_playwright() as p:
        browser = p.chromium.launch()
        ctx = browser.new_context(viewport={"width": 1440, "height": 900})
        page = ctx.new_page()
        login(page)
        page.screenshot(path=str(OUT / "preview.png"), full_page=False)
        ctx.close()
        mctx = browser.new_context(
            viewport={"width": 390, "height": 844},
            is_mobile=True,
            has_touch=True,
            device_scale_factor=2,
        )
        mp = mctx.new_page()
        login(mp)
        mp.screenshot(path=str(OUT / "preview-mobile.png"), full_page=False)
        mctx.close()
        browser.close()
    print("geschrieben:", OUT / "preview.png", OUT / "preview-mobile.png")


if __name__ == "__main__":
    sys.exit(main())
