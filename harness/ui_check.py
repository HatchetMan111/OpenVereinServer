#!/usr/bin/env python3
"""UI-/PWA-Check für OpenVerein (Playwright/Chromium) – Mobil, Tablet, Desktop.

Prüft eine laufende Instanz:
  Mobil (320/360/375/390/414/430 px, Emulation):
    - kein horizontales Scrollen (scrollWidth ≤ innerWidth, scrollX bleibt 0)
    - html overflow-x: clip, overscroll-behavior-x: none
    - innere horizontale Scroller: overscroll-behavior-x: contain
    - sichtbare Eingabefelder ≥ 16px Schrift (kein iOS-Safari-Auto-Zoom)
    - sichtbare Touch-Ziele ≥ 40px hoch
  Desktop/Tablet (768/1024/1280/1440/1920 px):
    - kein horizontales Scrollen, Hauptinhalt sichtbar
    - :focus-visible-Fokusringe bei Tab-Navigation
  Dialog/Sheet (Mitglied anlegen):
    - öffnet, passt in den Viewport (320 px und 1440 px), Schließen erreichbar
  PWA:
    - Manifest-Link + Felder, Icons 192/512/maskable + apple-touch 180 + Favicon
    - Meta-Tags (viewport-fit=cover, theme-color, apple-mobile-web-app-*)
    - sw.js = 200; auf localhost/HTTPS: Service Worker ready, App-Shell gecacht,
      keine /api-Einträge im Cache, Offline-Banner + Shell nach Reload (online-only)
  Screenshots (optional) in $SHOTS_DIR

Usage:
  BASE_URL=http://10.120.1.208:3300 SHOTS_DIR=/tmp/ov-shots \
  OV_EMAIL=demo@openverein.example OV_PASSWORD=verein-demo-2026 \
  AUTH_ROUTES=/,/mitglieder,/gruppen,/termine,/buchhaltung python3 harness/ui_check.py
  # Offline/SW-Test über SSH-Tunnel:
  OFFLINE_URL=http://localhost:13300 python3 harness/ui_check.py
"""

from __future__ import annotations

import json
import os
import sys
import time
from pathlib import Path

from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:3300").rstrip("/")
OFFLINE_URL = os.environ.get("OFFLINE_URL", "").rstrip("/")
SHOTS = os.environ.get("SHOTS_DIR", "")
ROUTES = [p for p in os.environ.get("ROUTES", "/,/anmelden").split(",") if p]
AUTH_ROUTES = [p for p in os.environ.get("AUTH_ROUTES", "").split(",") if p]
OV_EMAIL = os.environ.get("OV_EMAIL", "")
OV_PASSWORD = os.environ.get("OV_PASSWORD", "")
MODAL_ROUTE = os.environ.get("MODAL_ROUTE", "/mitglieder")
SKIP_MODAL = os.environ.get("SKIP_MODAL", "") == "1"
WIDTHS = [320, 360, 375, 390, 414, 430]
DESKTOP_SIZES = [(768, 1024), (1024, 1024), (1280, 800), (1440, 900), (1920, 1080)]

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

DESKTOP_JS = r"""
() => {
  const iw = window.innerWidth;
  const de = document.documentElement;
  const body = document.body;
  const out = {
    iw,
    scrollWidth: de.scrollWidth,
    bodyScrollWidth: body.scrollWidth,
    scrollX: 0,
    overflowing: [],
    textLen: (body.innerText || "").trim().length,
    main: null,
  };
  window.scrollTo(200, 0);
  out.scrollX = window.scrollX;
  const visible = (el) => {
    const r = el.getBoundingClientRect();
    if (r.width === 0 || r.height === 0) return false;
    const cs = getComputedStyle(el);
    return cs.visibility !== "hidden" && cs.display !== "none" && parseFloat(cs.opacity) > 0;
  };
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
  const main = document.querySelector("main, [role='main'], .main, .content");
  if (main && visible(main)) {
    const r = main.getBoundingClientRect();
    out.main = { w: Math.round(r.width), h: Math.round(r.height), left: Math.round(r.left) };
  }
  return out;
}
"""

PWA_JS = r"""
async () => {
  const out = {
    manifestHref: null, manifestStatus: 0, manifestType: "",
    manifest: null, manifestError: "",
    meta: {}, metaAll: [],
    icons: [], apple: null, favicon: null,
    sw: null, errors: [],
  };
  for (const m of document.querySelectorAll("meta[name]")) out.metaAll.push([m.getAttribute("name"), m.getAttribute("content") || ""]);
  for (const [n, c] of out.metaAll) { if (!(n in out.meta)) out.meta[n] = c; }
  out.metaAll = out.metaAll.filter(([n]) => ["viewport", "theme-color", "description", "apple-mobile-web-app-capable", "apple-mobile-web-app-status-bar-style", "apple-mobile-web-app-title", "mobile-web-app-capable"].includes(n));

  const link = document.querySelector('link[rel="manifest"]');
  if (!link) {
    out.errors.push("kein <link rel=manifest>");
  } else {
    out.manifestHref = link.getAttribute("href");
    try {
      const r = await fetch(link.href, { cache: "no-store" });
      out.manifestStatus = r.status;
      out.manifestType = r.headers.get("content-type") || "";
      if (r.ok) {
        out.manifest = await r.json();
      } else {
        out.manifestError = "HTTP " + r.status;
      }
    } catch (e) {
      out.manifestError = String(e);
    }
  }

  const dims = async (url) => {
    const r = await fetch(url, { cache: "no-store" });
    const ct = r.headers.get("content-type") || "";
    let w = 0, h = 0;
    if (r.ok) {
      const blob = await r.blob();
      const objUrl = URL.createObjectURL(blob);
      try {
        await new Promise((res) => {
          const img = new Image();
          img.onload = () => { w = img.naturalWidth; h = img.naturalHeight; res(); };
          img.onerror = () => res();
          img.src = objUrl;
        });
      } finally {
        URL.revokeObjectURL(objUrl);
      }
    }
    return { status: r.status, type: ct, w, h };
  };

  if (out.manifest && Array.isArray(out.manifest.icons)) {
    for (const ic of out.manifest.icons) {
      const url = new URL(ic.src, document.baseURI).href;
      const info = await dims(url);
      out.icons.push({ ...ic, ...info });
    }
  }
  const appleLink = document.querySelector('link[rel="apple-touch-icon"]');
  if (appleLink) out.apple = { href: appleLink.getAttribute("href"), ...(await dims(appleLink.href)) };
  const favLink = document.querySelector('link[rel~="icon"]');
  if (favLink) out.favicon = { href: favLink.getAttribute("href"), ...(await dims(favLink.href)) };

  try {
    const r = await fetch("/sw.js", { cache: "no-store" });
    out.sw = { status: r.status, type: r.headers.get("content-type") || "", len: (await r.text()).length };
  } catch (e) {
    out.sw = { status: 0, type: "", len: 0, error: String(e) };
  }
  out.secure = window.isSecureContext;
  out.swSupported = "serviceWorker" in navigator;
  return out;
}
"""


def screenshot(page, name, width=1440, height=1000, full_page=True):
    if not SHOTS:
        return
    Path(SHOTS).mkdir(parents=True, exist_ok=True)
    page.set_viewport_size({"width": width, "height": height})
    page.wait_for_timeout(300)
    page.screenshot(path=str(Path(SHOTS) / f"{name}.png"), full_page=full_page)


def check_state(page, name, errors, widths=None, heights=None, is_mobile=True):
    for width in (widths or WIDTHS):
        height = (heights or {}).get(width, 844)
        page.set_viewport_size({"width": width, "height": height})
        page.wait_for_timeout(150)
        res = page.evaluate(CHECK_JS if is_mobile else DESKTOP_JS)
        problems = []
        if res["scrollWidth"] > width + 1 or res["bodyScrollWidth"] > width + 1:
            problems.append(f"horizontal overflow: doc={res['scrollWidth']} body={res['bodyScrollWidth']} (vw={width})")
        if res["scrollX"] != 0:
            problems.append(f"scrollX={res['scrollX']}")
        if res["overflowing"]:
            problems.append(f"overflowing: {res['overflowing'][:5]}")
        if is_mobile:
            if res["htmlOverflowX"] != "clip":
                problems.append(f"html overflow-x={res['htmlOverflowX']}")
            if res["htmlOverscrollX"] != "none":
                problems.append(f"overscroll-behavior-x={res['htmlOverscrollX']}")
            if res["smallInputs"]:
                problems.append(f"inputs <16px: {res['smallInputs'][:4]}")
            if res["badScrollers"]:
                problems.append(f"scroller ohne contain: {res['badScrollers'][:4]}")
            if res["smallTargets"]:
                problems.append(f"Touch-Ziele <40px: {res['smallTargets'][:5]}")
        else:
            if res["textLen"] < 20:
                problems.append(f"Seite wirkt leer (textLen={res['textLen']})")
            if res["main"] is None and name not in ("root", "anmelden"):
                problems.append("kein sichtbarer Hauptbereich (main/.main/.content)")
        print(f"[{'OK  ' if not problems else 'FAIL'}] {name} @ {width}px" + ("" if not problems else " :: " + " | ".join(problems)))
        if problems:
            errors.append(f"{name}@{width}: " + " | ".join(problems))


def check_focus(page, name, errors, stops=10):
    page.evaluate("() => { if (document.activeElement && document.activeElement.blur) document.activeElement.blur(); }")
    good = 0
    seen = []
    for _ in range(stops):
        page.keyboard.press("Tab")
        info = page.evaluate(
            """() => {
              const el = document.activeElement;
              if (!el || el === document.body) return null;
              const cs = getComputedStyle(el);
              const r = el.getBoundingClientRect();
              const visible = r.width > 0 && r.height > 0 && cs.visibility !== "hidden";
              const ow = parseFloat(cs.outlineWidth) || 0;
              const outline = cs.outlineStyle !== "none" && ow >= 1;
              const shadow = cs.boxShadow && cs.boxShadow !== "none";
              return { tag: el.tagName, text: (el.textContent || el.getAttribute("aria-label") || "").trim().slice(0, 30),
                       focusVisible: el.matches(":focus-visible"), outline, shadow, visible };
            }"""
        )
        if info and info["visible"] and (info["outline"] or info["shadow"]):
            good += 1
            seen.append(f"{info['tag']}:{info['text']}")
    if good < 2:
        errors.append(f"{name}: nur {good} sichtbare Fokusringe bei {stops} Tab-Stopps ({seen[:3]})")
        print(f"[FAIL] {name} Fokus: nur {good} sichtbare Fokusringe bei {stops} Tab-Stopps")
    else:
        print(f"[OK  ] {name} Fokus: {good} sichtbare Fokusringe ({', '.join(seen[:4])})")


def check_modal(page, name, errors, width=390, height=844):
    """Öffnet das Sheet 'Mitglied anlegen' und prüft Viewport-Passung + Schließen."""
    page.set_viewport_size({"width": width, "height": height})
    try:
        page.goto(BASE + MODAL_ROUTE, wait_until="networkidle", timeout=30000)
        page.wait_for_timeout(700)
        btn = page.get_by_role("button", name="Mitglied anlegen").first
        if btn.count() == 0:
            errors.append(f"modal@{width}: Button 'Mitglied anlegen' fehlt")
            print(f"[FAIL] modal @ {width}px :: Button 'Mitglied anlegen' fehlt")
            return
        btn.click()
        dialog = page.locator("dialog.sheet[open]")
        dialog.wait_for(timeout=8000)
        page.wait_for_timeout(450)
        info = page.evaluate(
            """() => {
              const d = document.querySelector("dialog.sheet[open]");
              if (!d) return null;
              const r = d.getBoundingClientRect();
              const close = d.querySelector("button[aria-label='Schließen'], button[aria-label='Schliessen']");
              const cr = close ? close.getBoundingClientRect() : null;
              const body = d.querySelector(".sheet-body");
              const h2 = d.querySelector("h2");
              return {
                left: r.left, right: r.right, top: r.top, bottom: r.bottom, width: r.width, height: r.height,
                vw: window.innerWidth, vh: window.innerHeight,
                close: cr ? { w: cr.width, h: cr.height, left: cr.left, right: cr.right, top: cr.top, bottom: cr.bottom } : null,
                bodyScrollable: body ? getComputedStyle(body).overflowY : null,
                bodyScrollH: body ? body.scrollHeight : 0, bodyClientH: body ? body.clientHeight : 0,
                h2: h2 ? (h2.textContent || "").trim() : "",
                textLen: (d.innerText || "").trim().length,
              };
            }"""
        )
        problems = []
        if not info:
            problems.append("Sheet nicht gefunden")
        else:
            if info["left"] < -0.5 or info["right"] > info["vw"] + 0.5:
                problems.append(f"Sheet horizontal außerhalb ({info['left']:.0f}..{info['right']:.0f} bei vw={info['vw']})")
            if info["top"] < -0.5 or info["bottom"] > info["vh"] + 0.5:
                problems.append(f"Sheet vertikal außerhalb ({info['top']:.0f}..{info['bottom']:.0f} bei vh={info['vh']})")
            if not info["close"]:
                problems.append("Schließen-Button fehlt")
            else:
                c = info["close"]
                if c["w"] < 24 or c["h"] < 24:
                    problems.append(f"Schließen-Button zu klein ({c['w']:.0f}x{c['h']:.0f})")
                if width <= 430 and c["h"] < 40:
                    problems.append(f"Schließen-Button Touch-Ziel <40px ({c['h']:.0f})")
                if c["left"] < -0.5 or c["right"] > info["vw"] + 0.5 or c["top"] < -0.5 or c["bottom"] > info["vh"] + 0.5:
                    problems.append("Schließen-Button nicht im Viewport")
            if info["bodyScrollH"] > info["bodyClientH"] + 1 and info["bodyScrollable"] not in ("auto", "scroll"):
                problems.append(f"Sheet-Body scrollt nicht ({info['bodyScrollable']})")
            if info["textLen"] < 10:
                problems.append("Sheet leer")
        print(f"[{'OK  ' if not problems else 'FAIL'}] modal {name} @ {width}px" + ("" if not problems else " :: " + " | ".join(problems)))
        if problems:
            errors.append(f"modal {name}@{width}: " + " | ".join(problems))
        screenshot(page, f"modal-{name}-{width}", width=width, height=height, full_page=False)
        close = page.locator("dialog.sheet[open] button[aria-label='Schließen'], dialog.sheet[open] button[aria-label='Schliessen']")
        close.first.click()
        page.wait_for_timeout(350)
        if page.locator("dialog.sheet[open]").count() > 0:
            errors.append(f"modal {name}@{width}: Sheet schließt nicht")
            print(f"[FAIL] modal {name} @ {width}px :: Sheet schließt nicht")
        else:
            print(f"[OK  ] modal {name} @ {width}px geschlossen")
    except Exception as exc:  # noqa: BLE001
        errors.append(f"modal {name}@{width}: {exc}")
        print(f"[FAIL] modal {name} @ {width}px :: {exc}")


def check_pwa(page, errors):
    print("→ PWA-Bausteine prüfen ...")
    res = page.evaluate(PWA_JS)
    problems = list(res["errors"])
    m = res.get("manifest")
    if res["manifestStatus"] != 200 or not isinstance(m, dict):
        problems.append(f"Manifest nicht ladbar (HTTP {res['manifestStatus']}, {res.get('manifestError')})")
    else:
        for field in ("name", "short_name", "description", "start_url", "scope", "display", "theme_color", "background_color", "lang"):
            if not m.get(field):
                problems.append(f"Manifest-Feld fehlt: {field}")
        if m.get("display") != "standalone":
            problems.append(f"Manifest display={m.get('display')} (erwartet standalone)")
        if "manifest" not in res["manifestType"]:
            problems.append(f"Manifest Content-Type={res['manifestType']!r}")
        icons = res["icons"]
        def has_icon(size: str, purpose: str | None = None):
            return any(ic.get("sizes") == size and ic["status"] == 200 and (purpose is None or ic.get("purpose") == purpose) for ic in icons)
        if not has_icon("192x192"):
            problems.append("Manifest-Icon 192x192 fehlt/HTTP≠200")
        if not has_icon("512x512"):
            problems.append("Manifest-Icon 512x512 fehlt/HTTP≠200")
        if not has_icon("512x512", "maskable"):
            problems.append("Manifest-Icon 512x512 maskable fehlt/HTTP≠200")
        for ic in icons:
            want = ic.get("sizes", "")
            w, h = ic.get("w", 0), ic.get("h", 0)
            if ic["status"] != 200:
                problems.append(f"Icon {ic.get('src')}: HTTP {ic['status']}")
            elif f"{w}x{h}" != want:
                problems.append(f"Icon {ic.get('src')}: geladen {w}x{h}, deklariert {want}")
            print(f"    Icon {ic.get('src')} [{ic.get('purpose')}] {w}x{h} HTTP {ic['status']} ({ic.get('type')})")
    apple = res.get("apple")
    if not apple or apple["status"] != 200:
        problems.append(f"apple-touch-icon fehlt/HTTP≠200 ({apple})")
    else:
        if apple["w"] != 180 or apple["h"] != 180:
            problems.append(f"apple-touch-icon ist {apple['w']}x{apple['h']} (erwartet 180x180)")
        if "180" not in (apple.get("href") or ""):
            problems.append(f"apple-touch-icon href unerwartet: {apple.get('href')}")
    fav = res.get("favicon")
    if not fav or fav["status"] != 200:
        problems.append(f"Favicon fehlt/HTTP≠200 ({fav})")
    meta = res["meta"]
    vp = meta.get("viewport", "")
    if "viewport-fit=cover" not in vp:
        problems.append(f"viewport ohne viewport-fit=cover: {vp!r}")
    for name in ("theme-color", "description", "apple-mobile-web-app-capable", "apple-mobile-web-app-title", "mobile-web-app-capable"):
        if not meta.get(name):
            problems.append(f"<meta name={name}> fehlt")
    if meta.get("apple-mobile-web-app-capable") != "yes":
        problems.append("apple-mobile-web-app-capable != yes")
    if res["sw"]["status"] != 200 or res["sw"]["len"] < 100:
        problems.append(f"sw.js nicht ausgeliefert (HTTP {res['sw'].get('status')}, {res['sw'].get('len')} B)")
    if "javascript" not in res["sw"].get("type", ""):
        problems.append(f"sw.js Content-Type={res['sw'].get('type')!r}")
    if type(m) is dict and meta.get("theme-color") and m.get("theme_color") and meta["theme-color"].lower() != m["theme_color"].lower():
        problems.append(f"theme-color {meta['theme-color']} != Manifest {m['theme_color']}")
    print(f"    Manifest: HTTP {res['manifestStatus']} ({res['manifestType']}), name={m.get('name') if isinstance(m, dict) else '?'}")
    print(f"    Meta: viewport={vp!r}, theme-color={meta.get('theme-color')!r}, SW HTTP {res['sw']['status']} ({res['sw'].get('type')}), secureContext={res.get('secure')}")
    if problems:
        errors.append("PWA: " + " | ".join(problems))
        print(f"[FAIL] PWA :: {' | '.join(problems)}")
    else:
        print("[OK  ] PWA-Bausteine vollständig")
    return res


def check_offline(browser, url, errors):
    print(f"→ Offline-/Service-Worker-Test gegen {url} ...")
    ctx = browser.new_context(viewport={"width": 390, "height": 844}, is_mobile=True, has_touch=True, device_scale_factor=2)
    page = ctx.new_page()
    page_errors: list[str] = []
    page.on("pageerror", lambda exc: page_errors.append(str(exc)))
    try:
        page.goto(url + "/", wait_until="networkidle", timeout=30000)
        page.wait_for_timeout(600)
        ready = page.evaluate(
            """async () => {
              if (!("serviceWorker" in navigator)) return { ok: false, reason: "kein serviceWorker" };
              const timeout = new Promise((res) => setTimeout(() => res({ ok: false, reason: "timeout 15s" }), 15000));
              const reg = navigator.serviceWorker.ready.then((r) => ({ ok: true, scope: r.scope, active: !!(r.active || navigator.serviceWorker.controller) }));
              return Promise.race([reg, timeout]);
            }"""
        )
        problems = []
        if not ready.get("ok"):
            problems.append(f"Service Worker nicht ready: {ready.get('reason')}")
        else:
            print(f"    Service Worker ready, Scope {ready.get('scope')}, active={ready.get('active')}")
        try:
            page.wait_for_function("async () => (await caches.keys()).length > 0", timeout=15000)
        except Exception as exc:  # noqa: BLE001
            problems.append(f"kein Cache angelegt: {exc}")
        caches_info = page.evaluate(
            """async () => {
              const keys = await caches.keys();
              const out = [];
              for (const k of keys) {
                const c = await caches.open(k);
                const reqs = await c.keys();
                out.push({ name: k, urls: reqs.map((r) => new URL(r.url).pathname) });
              }
              return out;
            }"""
        )
        shell = next((c for c in caches_info if c["name"].startswith("openverein-shell-")), None)
        if not shell:
            problems.append(f"kein openverein-shell-Cache ({[c['name'] for c in caches_info]})")
        else:
            if "/index.html" not in shell["urls"]:
                problems.append("App-Shell /index.html nicht im Cache")
            bad = [u for u in shell["urls"] if u.startswith("/api") or u.startswith("/mcp") or u.startswith("/oauth")]
            if bad:
                problems.append(f"API-Pfade im Cache: {bad[:5]}")
            print(f"    Cache {shell['name']}: {len(shell['urls'])} Dateien (keine /api)")
        # Schreibprobe: Cache-Einträge nach einem Reload noch da? Offline-Test:
        ctx.set_offline(True)
        page.reload(wait_until="domcontentloaded", timeout=15000)
        page.wait_for_timeout(900)
        banner = page.locator("#ov-offline-banner")
        banner_text = banner.inner_text() if banner.count() else ""
        root_text = page.evaluate("() => (document.getElementById('root')?.innerText || document.body.innerText || '').trim()")
        if not banner.count():
            problems.append("Offline-Banner fehlt nach Reload")
        elif "Keine Verbindung" not in banner_text:
            problems.append(f"Offline-Banner-Text unerwartet: {banner_text[:80]!r}")
        if len(root_text) < 20:
            problems.append(f"Offline wirkt die Seite leer (root-Text {len(root_text)} Zeichen)")
        print(f"    Offline-Reload: banner={bool(banner.count())}, root-Text={len(root_text)} Zeichen")
        screenshot(page, "offline-banner-390", width=390, height=844, full_page=False)
        # Deep-Link offline
        page.goto(url + "/mitglieder", wait_until="domcontentloaded", timeout=15000)
        page.wait_for_timeout(900)
        deep_banner = page.locator("#ov-offline-banner").count() > 0
        deep_text = page.evaluate("() => (document.getElementById('root')?.innerText || document.body.innerText || '').trim()")
        if not deep_banner or len(deep_text) < 20:
            problems.append(f"Deep-Link offline leer/ohne Banner (banner={deep_banner}, text={len(deep_text)})")
        else:
            print(f"    Offline-Deep-Link /mitglieder: Banner + {len(deep_text)} Zeichen")
        ctx.set_offline(False)
        page.goto(url + "/", wait_until="networkidle", timeout=30000)
        page.wait_for_timeout(700)
        if page.locator("#ov-offline-banner").count() > 0:
            problems.append("Offline-Banner bleibt nach Wiederherstellung sichtbar")
        if page_errors:
            print(f"    Hinweis: JS-Fehler im Offline-Modus: {page_errors[:3]}")
        if problems:
            errors.append("Offline: " + " | ".join(problems))
            print(f"[FAIL] Offline :: {' | '.join(problems)}")
        else:
            print("[OK  ] Offline: App-Shell + Banner + Deep-Link, keine API im Cache")
    except Exception as exc:  # noqa: BLE001
        errors.append(f"Offline-Test: {exc}")
        print(f"[FAIL] Offline :: {exc}")
    finally:
        ctx.close()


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
            # Desktop/Tablet
            dctx = browser.new_context(viewport={"width": 1440, "height": 900})
            dpage = dctx.new_page()
            dconsole: list[str] = []
            dpage.on("pageerror", lambda exc: dconsole.append(str(exc)))
            dpage.goto(BASE + route, wait_until="networkidle", timeout=30000)
            dpage.wait_for_timeout(500)
            check_state(dpage, name, errors, widths=[w for w, _ in DESKTOP_SIZES], heights=dict(DESKTOP_SIZES), is_mobile=False)
            if dconsole:
                errors.append(f"{name}: JS-Fehler (Desktop): {dconsole[:3]}")
                print(f"[FAIL] {name} JS-Fehler (Desktop): {dconsole[:3]}")
            for width, height in ((768, 1024), (1440, 900)):
                screenshot(dpage, f"{name}-desktop-{width}", width=width, height=height, full_page=(width == 768))
            dctx.close()

        # 2) Angemeldete Seiten (Login über die echte UI, ein Login für alle Breiten)
        if AUTH_ROUTES and OV_EMAIL and OV_PASSWORD:
            ctx = browser.new_context(
                viewport={"width": 390, "height": 844},
                is_mobile=True,
                has_touch=True,
                device_scale_factor=3,
            )
            page = ctx.new_page()
            console_errors = []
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

            # Modal/Sheet auf Mobilgrößen
            if not SKIP_MODAL:
                check_modal(page, "mobile", errors, width=390)
                check_modal(page, "mobile", errors, width=320)

            # Desktop mit derselben Session (Cookies via storage_state)
            state = ctx.storage_state()
            ctx.close()
            dctx = browser.new_context(viewport={"width": 1440, "height": 900}, storage_state=state)
            dpage = dctx.new_page()
            dconsole = []
            dpage.on("pageerror", lambda exc: dconsole.append(str(exc)))
            for route in AUTH_ROUTES:
                name = "auth-root" if route == "/" else "auth-" + route.strip("/").replace("/", "_")
                dpage.goto(BASE + route, wait_until="networkidle", timeout=30000)
                dpage.wait_for_timeout(800)
                check_state(dpage, name, errors, widths=[w for w, _ in DESKTOP_SIZES], heights=dict(DESKTOP_SIZES), is_mobile=False)
                if route == AUTH_ROUTES[0]:
                    check_focus(dpage, name, errors)
                for width, height in ((768, 1024), (1440, 900)):
                    screenshot(dpage, f"{name}-desktop-{width}", width=width, height=height, full_page=(width == 768))
            if not SKIP_MODAL:
                check_modal(dpage, "desktop", errors, width=1440, height=900)
            if dconsole:
                errors.append(f"auth: JS-Fehler (Desktop): {dconsole[:3]}")
                print(f"[FAIL] auth JS-Fehler (Desktop): {dconsole[:3]}")
            dctx.close()

        # 3) PWA-Bausteine (Manifest/Icons/Meta/SW)
        pctx = browser.new_context(viewport={"width": 390, "height": 844}, is_mobile=True, has_touch=True, device_scale_factor=3)
        ppage = pctx.new_page()
        ppage.goto(BASE + "/", wait_until="networkidle", timeout=30000)
        ppage.wait_for_timeout(400)
        check_pwa(ppage, errors)
        pctx.close()

        # 4) Service Worker + Offline (nur Secure Context: localhost/HTTPS)
        off_url = OFFLINE_URL
        if not off_url and (BASE.startswith("http://127.0.0.1") or BASE.startswith("http://localhost")):
            off_url = BASE
        if off_url:
            check_offline(browser, off_url, errors)
        else:
            print("→ Offline/SW-Test übersprungen (BASE ist kein Secure Context; OFFLINE_URL=http://localhost:<tunnelport> setzen)")
        browser.close()

    if errors:
        print(f"\n✘ {len(errors)} Problem(e) gefunden")
        for e in errors:
            print("  - " + e)
        return 1
    print("\n✔ 0 Probleme bei allen Breiten, Modal, PWA und Offline")
    return 0


if __name__ == "__main__":
    sys.exit(main())
