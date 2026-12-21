#!/usr/bin/env python3
"""Mobiler UI-Check für OpenVerein (Playwright/Chromium, Chromium Mobile-Emulation).

Prüft eine laufende Instanz bei 320 / 360 / 375 / 390 / 414 / 430 px:
  - kein horizontales Scrollen (scrollWidth ≤ innerWidth, scrollX bleibt 0)
  - html overflow-x: clip, overscroll-behavior-x: none
  - innere horizontale Scroller: overscroll-behavior-x: contain
  - sichtbare Eingabefelder ≥ 16px Schrift (kein iOS-Safari-Auto-Zoom)
  - sichtbare Touch-Ziele ≥ 40px hoch
  - keine JS-Fehler
Screenshots (optional) bei 390 und 320 px in $SHOTS_DIR

Usage:
  BASE_URL=http://10.120.1.208:3300 SHOTS_DIR=/tmp/ov-shots python3 harness/ui_check.py
"""

from __future__ import annotations

import os
import sys
from pathlib import Path

from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:3300").rstrip("/")
SHOTS = os.environ.get("SHOTS_DIR", "")
ROUTES = [p for p in os.environ.get("ROUTES", "/,/anmelden").split(",") if p]
AUTH_ROUTES = [p for p in os.environ.get("AUTH_ROUTES", "").split(",") if p]
OV_EMAIL = os.environ.get("OV_EMAIL", "")
OV_PASSWORD = os.environ.get("OV_PASSWORD", "")
WIDTHS = [320, 360, 375, 390, 414, 430]

CHECK_JS = r"""
() => {
  const iw = window.innerWidth;
  const de = document.documentElement;
  const body = document.body;
  const out = {
    iw,
    scrollWidth: de.scrollWidth,
    bodyScrollWidth: body.scrollWidth,
    scrollX: 0,
    htmlOverflowX: getComputedStyle(de).overflowX,
    htmlOverscrollX: getComputedStyle(de).overscrollBehaviorX,
    bodyOverflowX: getComputedStyle(body).overflowX,
    smallInputs: [],
    overflowing: [],
    smallTargets: [],
    badScrollers: [],
  };
  window.scrollTo(200, 0);
  out.scrollX = window.scrollX;

  const visible = (el) => {
    const r = el.getBoundingClientRect();
    if (r.width === 0 || r.height === 0) return false;
    const cs = getComputedStyle(el);
    return cs.visibility !== "hidden" && cs.display !== "none" && parseFloat(cs.opacity) > 0;
  };

  for (const el of document.querySelectorAll("input, select, textarea")) {
    if (!visible(el)) continue;
    if (el.type === "checkbox" || el.type === "radio" || el.type === "hidden") continue;
    const fs = parseFloat(getComputedStyle(el).fontSize);
    if (fs < 16) out.smallInputs.push({ tag: el.tagName, type: el.type, fontSize: fs });
  }

  const inScroller = (el) => {
    let p = el.parentElement;
    while (p && p !== document.body) {
      const cs = getComputedStyle(p);
      if (["auto", "scroll"].includes(cs.overflowX) && p.scrollWidth > p.clientWidth + 1) return true;
      p = p.parentElement;
    }
    return false;
  };

  const clippedByAncestor = (el) => {
    let p = el.parentElement;
    while (p && p !== document.documentElement) {
      const cs = getComputedStyle(p);
      if (["hidden", "clip"].includes(cs.overflowX)) return true;
      p = p.parentElement;
    }
    return false;
  };

  for (const el of document.querySelectorAll("body *")) {
    if (!visible(el)) continue;
    const r = el.getBoundingClientRect();
    if (r.right > iw + 0.5 || r.left < -0.5) {
      if (!inScroller(el) && !clippedByAncestor(el)) {
        out.overflowing.push({
          tag: el.tagName,
          cls: (el.className || "").toString().slice(0, 60),
          text: (el.textContent || "").trim().slice(0, 40),
          left: Math.round(r.left),
          right: Math.round(r.right),
        });
      }
    }
  }

  for (const el of document.querySelectorAll("body *")) {
    if (!visible(el)) continue;
    const cs = getComputedStyle(el);
    if (["auto", "scroll"].includes(cs.overflowX) && el.scrollWidth > el.clientWidth + 1) {
      if (cs.overscrollBehaviorX !== "contain") {
        out.badScrollers.push({
          tag: el.tagName,
          cls: (el.className || "").toString().slice(0, 60),
          overscroll: cs.overscrollBehaviorX,
        });
      }
    }
  }

  for (const el of document.querySelectorAll("button, a.btn, a[role='button']")) {
    if (!visible(el)) continue;
    const r = el.getBoundingClientRect();
    if (r.height < 40) {
      out.smallTargets.push({
        tag: el.tagName,
        cls: (el.className || "").toString().slice(0, 50),
        text: (el.textContent || "").trim().slice(0, 30),
        h: Math.round(r.height),
      });
    }
  }
  return out;
}
"""


def check_state(page, name, errors):
    for width in WIDTHS:
        page.set_viewport_size({"width": width, "height": 844})
        page.wait_for_timeout(150)
        res = page.evaluate(CHECK_JS)
        problems = []
        if res["scrollWidth"] > width + 1 or res["bodyScrollWidth"] > width + 1:
            problems.append(f"horizontal overflow: doc={res['scrollWidth']} body={res['bodyScrollWidth']} (vw={width})")
        if res["scrollX"] != 0:
            problems.append(f"scrollX={res['scrollX']}")
        if res["htmlOverflowX"] != "clip":
            problems.append(f"html overflow-x={res['htmlOverflowX']}")
        if res["htmlOverscrollX"] != "none":
            problems.append(f"overscroll-behavior-x={res['htmlOverscrollX']}")
        if res["smallInputs"]:
            problems.append(f"inputs <16px: {res['smallInputs'][:4]}")
        if res["overflowing"]:
            problems.append(f"overflowing: {res['overflowing'][:5]}")
        if res["badScrollers"]:
            problems.append(f"scroller ohne contain: {res['badScrollers'][:4]}")
        if res["smallTargets"]:
            problems.append(f"Touch-Ziele <40px: {res['smallTargets'][:5]}")
        print(f"[{'OK  ' if not problems else 'FAIL'}] {name} @ {width}px" + ("" if not problems else " :: " + " | ".join(problems)))
        if problems:
            errors.append(f"{name}@{width}: " + " | ".join(problems))


def screenshot(page, name, width=1440, height=1000):
    if not SHOTS:
        return
    Path(SHOTS).mkdir(parents=True, exist_ok=True)
    page.set_viewport_size({"width": width, "height": height})
    page.wait_for_timeout(300)
    page.screenshot(path=str(Path(SHOTS) / f"{name}.png"), full_page=True)


def main() -> int:
    errors: list[str] = []
    print(f"OpenVerein UI-Check gegen {BASE} – Routen: {', '.join(ROUTES)}")
    if AUTH_ROUTES:
        print(f"Authentifiziert: {', '.join(AUTH_ROUTES)}")
    with sync_playwright() as p:
        browser = p.chromium.launch()
        # 1) Öffentliche Seiten (Einrichtung bzw. Login)
        for route in ROUTES:
            name = "root" if route == "/" else route.strip("/").replace("/", "_")
            for width in (390, 320):
                ctx = browser.new_context(
                    viewport={"width": width, "height": 844},
                    is_mobile=True,
                    has_touch=True,
                    device_scale_factor=3,
                )
                page = ctx.new_page()
                console_errors: list[str] = []
                page.on("pageerror", lambda exc: console_errors.append(str(exc)))
                page.goto(BASE + route, wait_until="networkidle", timeout=30000)
                page.wait_for_timeout(600)
                if width == 390:
                    check_state(page, name, errors)
                    if console_errors:
                        errors.append(f"{name}: JS-Fehler: {console_errors[:3]}")
                        print(f"[FAIL] {name} JS-Fehler: {console_errors[:3]}")
                screenshot(page, f"{name}-{width}", width=width, height=844)
                ctx.close()

        # 2) Angemeldete Seiten (Login über die echte UI, ein Login für alle Breiten)
        if AUTH_ROUTES and OV_EMAIL and OV_PASSWORD:
            ctx = browser.new_context(
                viewport={"width": 390, "height": 844},
                is_mobile=True,
                has_touch=True,
                device_scale_factor=3,
            )
            page = ctx.new_page()
            console_errors: list[str] = []
            page.on("pageerror", lambda exc: console_errors.append(str(exc)))
            page.goto(BASE + "/anmelden", wait_until="networkidle", timeout=30000)
            page.fill("input[name='email']", OV_EMAIL)
            page.fill("input[name='password']", OV_PASSWORD)
            page.get_by_role("button", name="Anmelden", exact=True).click()
            try:
                page.wait_for_url(lambda u: "/anmelden" not in u, timeout=20000)
            except Exception as exc:  # noqa: BLE001
                errors.append(f"Login fehlgeschlagen: {exc}")
                print(f"[FAIL] Login fehlgeschlagen: {exc}")
            page.wait_for_load_state("networkidle")
            page.wait_for_timeout(800)
            for route in AUTH_ROUTES:
                name = "auth-root" if route == "/" else "auth-" + route.strip("/").replace("/", "_")
                page.goto(BASE + route, wait_until="networkidle", timeout=30000)
                page.wait_for_timeout(800)
                h1 = page.locator("h1").first
                print(f"    {route}: h1={h1.inner_text() if h1.count() else '(keines)'}")
                check_state(page, name, errors)
                for width in (390, 320):
                    page.set_viewport_size({"width": width, "height": 844})
                    page.wait_for_timeout(300)
                    screenshot(page, f"{name}-{width}", width=width, height=844)
                page.set_viewport_size({"width": 390, "height": 844})
            if console_errors:
                errors.append(f"auth: JS-Fehler: {console_errors[:3]}")
                print(f"[FAIL] auth JS-Fehler: {console_errors[:3]}")
            ctx.close()
        browser.close()
    if errors:
        print(f"\n✘ {len(errors)} Problem(e) gefunden")
        for e in errors:
            print("  - " + e)
        return 1
    print("\n✔ 0 Probleme bei allen Breiten")
    return 0


if __name__ == "__main__":
    sys.exit(main())
