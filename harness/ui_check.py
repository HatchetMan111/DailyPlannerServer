#!/usr/bin/env python3
"""Mobiler UI-Check für Daily Planner (Playwright/Chromium).

Prüft eine laufende Instanz bei 320 / 360 / 375 / 390 / 414 / 430 px:
  - kein horizontales Scrollen (scrollWidth ≤ innerWidth, scrollX bleibt 0)
  - html overflow-x: clip, overscroll-behavior-x: none (Installer-CSS-Patch)
  - sichtbare input/select/textarea ≥ 16px Schrift (kein iOS-Safari-Auto-Zoom)
  - keine sichtbaren Überläufer außerhalb gekapselter Scroller/Clipper
  - Welcome-Seite, Onboarding-Modal, Day/Week-Ansicht, Suche, More-Menü,
    Contact- und Legal-Seiten ohne Console-/Page-Errors
  - Screenshots (optional) in $SHOTS_DIR

Usage:
  BASE_URL=http://10.120.1.20:8080 SHOTS_DIR=/tmp/dp-shots \
    python3 harness/ui_check.py
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:8080").rstrip("/")
SHOTS = os.environ.get("SHOTS_DIR", "")
WIDTHS = [320, 360, 375, 390, 414, 430]
HEIGHT = 844

ISSUES: list[str] = []
PASSED = 0

# Auf reinem HTTP (CT-IP ohne TLS) ignorieren Browser COOP und melden das in
# der Konsole – kein App-Fehler; über HTTPS ist die Meldung weg.
BENIGN_CONSOLE = (
    "The Cross-Origin-Opener-Policy header has been ignored, because the URL's origin was untrustworthy",
)


def ok(msg: str) -> None:
    global PASSED
    PASSED += 1
    if os.environ.get("UI_VERBOSE"):
        print(f"  ✔ {msg}")


def issue(msg: str) -> None:
    ISSUES.append(msg)
    print(f"  ✘ {msg}")


AUDIT_JS = r"""
() => {
  const de = document.documentElement, body = document.body;
  const cs = getComputedStyle(de);
  const visible = el => {
    const r = el.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0) return false;
    const s = getComputedStyle(el);
    return s.display !== 'none' && s.visibility !== 'hidden' && s.opacity !== '0';
  };
  const inputs = [...document.querySelectorAll('input, select, textarea')]
    .filter(visible)
    .map(el => ({
      tag: el.tagName.toLowerCase(),
      type: el.getAttribute('type') || '',
      cls: String(el.className || '').slice(0, 40),
      fs: parseFloat(getComputedStyle(el).fontSize) || 0,
    }));
  const clippedByAncestor = el => {
    for (let p = el.parentElement; p && p !== body && p !== de; p = p.parentElement) {
      const s = getComputedStyle(p);
      if (['auto', 'scroll', 'hidden', 'clip'].includes(s.overflowX)) return true;
      if (s.clipPath && s.clipPath !== 'none') return true;
    }
    return false;
  };
  const overflowers = [];
  for (const el of document.querySelectorAll('body *')) {
    if (!visible(el)) continue;
    if (el.closest('svg')) continue;
    const r = el.getBoundingClientRect();
    if (r.right <= 0 || r.left >= innerWidth) continue; // komplett außerhalb (Deko/SR-only)
    if (r.right > innerWidth + 0.5 || r.left < -0.5) {
      if (clippedByAncestor(el)) continue;
      overflowers.push({
        tag: el.tagName.toLowerCase(),
        cls: String(el.className || '').slice(0, 50),
        left: Math.round(r.left),
        right: Math.round(r.right),
      });
      if (overflowers.length >= 6) break;
    }
  }
  return {
    scrollWidth: de.scrollWidth,
    bodyScrollWidth: body.scrollWidth,
    innerWidth: innerWidth,
    overflowX: cs.overflowX,
    overscrollBehaviorX: cs.overscrollBehaviorX,
    inputs,
    overflowers,
  };
}
"""


def audit(page, label: str, width: int, errors: list[str]) -> None:
    data = page.evaluate(AUDIT_JS)
    page.evaluate("window.scrollTo(200, 0)")
    scroll_x = page.evaluate("window.scrollX")
    where = f"[{width}px] {label}"

    if data["scrollWidth"] <= data["innerWidth"] and data["bodyScrollWidth"] <= data["innerWidth"]:
        ok(f"{where}: kein horizontales Scrollen ({data['scrollWidth']} ≤ {data['innerWidth']})")
    else:
        issue(f"{where}: horizontales Scrollen scrollWidth={data['scrollWidth']} body={data['bodyScrollWidth']} innerWidth={data['innerWidth']}")
    if scroll_x == 0:
        ok(f"{where}: scrollX bleibt 0")
    else:
        issue(f"{where}: scrollX={scroll_x} nach scrollTo(200,0)")
    if data["overflowX"] == "clip" and data["overscrollBehaviorX"] == "none":
        ok(f"{where}: html overflow-x=clip, overscroll-behavior-x=none")
    else:
        issue(f"{where}: Schutzregeln fehlen (overflow-x={data['overflowX']}, overscroll-behavior-x={data['overscrollBehaviorX']})")
    too_small = [i for i in data["inputs"] if i["fs"] < 16]
    if not too_small:
        ok(f"{where}: alle {len(data['inputs'])} sichtbaren Eingabefelder ≥ 16px")
    else:
        detail = ", ".join(f"{i['tag']}.{i['cls']}({i['fs']:.1f}px)" for i in too_small[:4])
        issue(f"{where}: {len(too_small)} Eingabefelder < 16px: {detail}")
    if not data["overflowers"]:
        ok(f"{where}: keine sichtbaren Überläufer")
    else:
        detail = ", ".join(f"{o['tag']}.{o['cls']}[{o['left']}..{o['right']}]" for o in data["overflowers"][:4])
        issue(f"{where}: Überläufer: {detail}")
    for err in errors:
        issue(f"{where}: Console/Page-Error: {err[:200]}")


def shot(page, name: str) -> None:
    if SHOTS:
        Path(SHOTS).mkdir(parents=True, exist_ok=True)
        page.screenshot(path=str(Path(SHOTS) / f"{name}.png"), full_page=False)


def click_visible(page, name: str, timeout: int = 4000) -> bool:
    loc = page.get_by_role("button", name=name).locator("visible=true")
    try:
        if loc.count() == 0:
            return False
        loc.first.click(timeout=timeout)
        page.wait_for_timeout(350)
        return True
    except Exception:
        return False


def run() -> None:
    with sync_playwright() as p:
        browser = p.chromium.launch()
        for width in WIDTHS:
            ctx = browser.new_context(
                viewport={"width": width, "height": HEIGHT},
                is_mobile=True,
                has_touch=True,
                device_scale_factor=3,
            )
            errors: list[str] = []
            page = ctx.new_page()
            page.on("pageerror", lambda e: errors.append(f"pageerror: {e}"))
            page.on(
                "console",
                lambda m: errors.append(f"console: {m.text}")
                if m.type == "error" and not any(x in m.text for x in BENIGN_CONSOLE)
                else None,
            )

            # 1) Welcome-Seite (erster Besuch ohne localStorage leitet / → /welcome/)
            page.goto(BASE + "/welcome/", wait_until="networkidle")
            page.wait_for_timeout(400)
            audit(page, "welcome", width, errors)
            if width in (320, 390):
                shot(page, f"welcome-{width}")

            # 2) Planer mit Onboarding-Modal (?start umgeht den Erstbesuch-Redirect)
            errors.clear()
            page.goto(BASE + "/?start", wait_until="networkidle")
            page.wait_for_timeout(500)
            audit(page, "planner-onboarding", width, errors)
            if width in (320, 390):
                shot(page, f"onboarding-{width}")

            # 3) Onboarding abschließen → Day-Ansicht
            for label in ("Let’s set it up", "Continue", "Continue", "Start planning"):
                if not click_visible(page, label):
                    break
            page.wait_for_timeout(400)
            audit(page, "planner-day", width, errors)
            if width in (320, 390):
                shot(page, f"day-{width}")

            # 4) Suche (Modal mit Eingabefeld)
            if click_visible(page, "Search planner"):
                page.wait_for_timeout(300)
                audit(page, "planner-search", width, errors)
                if width == 390:
                    shot(page, f"search-{width}")
                page.keyboard.press("Escape")
                page.wait_for_timeout(300)

            # 5) More-Menü
            if click_visible(page, "More actions"):
                audit(page, "planner-more", width, errors)
                if width == 390:
                    shot(page, f"more-{width}")
                page.keyboard.press("Escape")
                page.wait_for_timeout(250)

            # 6) Wochenansicht
            if click_visible(page, "Show week"):
                page.wait_for_timeout(300)
                audit(page, "planner-week", width, errors)
                if width in (320, 390):
                    shot(page, f"week-{width}")

            # 7) Weitere öffentliche Seiten
            for label, path in (
                ("contact", "/contact/"),
                ("legal", "/legal/"),
                ("privacy", "/legal/privacy/"),
                ("terms", "/legal/terms/"),
            ):
                errors.clear()
                page.goto(BASE + path, wait_until="networkidle")
                page.wait_for_timeout(300)
                audit(page, label, width, errors)

            ctx.close()
        browser.close()


def main() -> int:
    print(f"UI-Check gegen {BASE} – Breiten {', '.join(str(w) for w in WIDTHS)} px")
    run()
    print(f"\nErgebnis: {PASSED} Prüfungen bestanden, {len(ISSUES)} Probleme")
    if ISSUES:
        for i in ISSUES:
            print(f"  - {i}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
