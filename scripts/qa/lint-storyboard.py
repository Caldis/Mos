#!/usr/bin/env python3
"""Static Storyboard & XIB integrity linter for Mos.

Catches silent Interface Builder breakages in ~50ms without launching Xcode:
  1. <customView customClass="X"> where Swift class X inherits from NSControl:
     verifies X explicitly overrides `isEnabled` with stored backing (or setter)
     and syncs `super.isEnabled`, preventing NSControl.init(coder:) from decoding
     `isEnabled == false` when the nib archive lacks NSCell / NSEnabled.
  2. Every `<action selector="foo:" target="id">` targeting a Mos custom class
     has a matching `@IBAction` or `@objc` declaration in Swift sources.
  3. Every `<outlet property="bar" destination="...">` on a Mos custom class
     has a matching `@IBOutlet` declaration (ignoring standard Cocoa outlets).
  4. Every `customClass="X" customModule="Mos"` exists in `Mos/` Swift sources.
"""

from __future__ import annotations

import pathlib
import re
import sys
import xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parents[2]
MOS_DIR = ROOT / "Mos"

# Standard AppKit / Cocoa outlets that live on superclasses (NSViewController, NSWindow, NSTableView, etc.)
STANDARD_COCOA_OUTLETS = {
    "contentView",
    "contentViewController",
    "dataSource",
    "delegate",
    "imageView",
    "initialFirstResponder",
    "menu",
    "nextKeyView",
    "tabView",
    "textField",
    "view",
    "window",
}

# Standard AppKit responder / menu / control actions that may target AppKit superclasses
STANDARD_COCOA_ACTIONS = {
    "performClose:",
    "orderFrontStandardAboutPanel:",
    "terminate:",
    "hide:",
    "hideOtherApplications:",
    "unhideAllApplications:",
    "performMiniaturize:",
    "performZoom:",
    "arrangeInFront:",
    "showHelp:",
    "cut:",
    "copy:",
    "paste:",
    "selectAll:",
    "undo:",
    "redo:",
}


def index_swift_sources(mos_dir: pathlib.Path):
    """Build lightweight indices of Mos Swift classes, inheritance, @IBAction/@objc, and @IBOutlet."""
    class_parents: dict[str, list[str]] = {}
    class_files: dict[str, list[pathlib.Path]] = {}
    class_bodies: dict[str, str] = {}

    class_decl_re = re.compile(
        r"(?:^|\n)\s*(?:(?:public|internal|private|fileprivate|open|final|@objc(?:\([^)]*\))?)\s+)*"
        r"class\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*<[^>]+>)?(?:\s*:\s*([^{]+))?\s*\{"
    )
    ext_decl_re = re.compile(
        r"(?:^|\n)\s*(?:(?:public|internal|private|fileprivate)\s+)*"
        r"extension\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*:\s*([^{]+))?\s*\{"
    )

    for swift_file in sorted(mos_dir.rglob("*.swift")):
        text = swift_file.read_text(encoding="utf-8", errors="replace")
        for m in class_decl_re.finditer(text):
            cls = m.group(1)
            parents_raw = m.group(2) or ""
            parents = [p.strip().split("<")[0].strip() for p in parents_raw.split(",") if p.strip()]
            class_parents.setdefault(cls, []).extend(parents)
            class_files.setdefault(cls, []).append(swift_file)
            class_bodies[cls] = class_bodies.get(cls, "") + "\n" + text
        for m in ext_decl_re.finditer(text):
            cls = m.group(1)
            class_bodies[cls] = class_bodies.get(cls, "") + "\n" + text

    def inherits_from(cls: str, ancestor: str, visited: set[str] | None = None) -> bool:
        if visited is None:
            visited = set()
        if cls in visited:
            return False
        visited.add(cls)
        for p in class_parents.get(cls, []):
            if p == ancestor or inherits_from(p, ancestor, visited):
                return True
        return False

    return class_parents, class_files, class_bodies, inherits_from


def collect_methods_and_outlets(cls: str, class_parents, class_bodies, visited=None):
    if visited is None:
        visited = set()
    if cls in visited:
        return set(), set()
    visited.add(cls)

    body = class_bodies.get(cls, "")
    # Match `@IBAction ... func name(` or `@objc ... func name(`
    action_re = re.compile(r"@(?:IBAction|objc(?:\([^)]*\))?)\s+(?:(?:private|fileprivate|internal|public|override|class|static|@MainActor)\s+)*func\s+([A-Za-z_][A-Za-z0-9_]*)")
    outlet_re = re.compile(r"@IBOutlet\s+(?:(?:weak|unowned|private|fileprivate|internal|public)\s+)*var\s+([A-Za-z_][A-Za-z0-9_]*)")

    actions = set(action_re.findall(body))
    outlets = set(outlet_re.findall(body))

    for parent in class_parents.get(cls, []):
        if parent in class_bodies:
            p_actions, p_outlets = collect_methods_and_outlets(parent, class_parents, class_bodies, visited)
            actions |= p_actions
            outlets |= p_outlets

    return actions, outlets


def main() -> int:
    class_parents, class_files, class_bodies, inherits_from = index_swift_sources(MOS_DIR)
    ib_files = sorted(list(MOS_DIR.rglob("*.storyboard")) + list(MOS_DIR.rglob("*.xib")))

    failures: list[str] = []
    checked_custom_controls = 0
    checked_actions = 0
    checked_outlets = 0
    checked_custom_classes = 0

    for ib_path in ib_files:
        rel = ib_path.relative_to(ROOT)
        tree = ET.parse(ib_path)
        root = tree.getroot()

        # Map every element id -> (tag, customClass, customModule)
        id_map: dict[str, tuple[str, str | None, str | None]] = {}
        for el in root.iter():
            eid = el.attrib.get("id")
            if eid:
                id_map[eid] = (el.tag, el.attrib.get("customClass"), el.attrib.get("customModule"))

        for el in root.iter():
            custom_class = el.attrib.get("customClass")
            custom_module = el.attrib.get("customModule")
            eid = el.attrib.get("id", "<no-id>")

            # Check 4: customModule="Mos" class exists
            if custom_class and custom_module == "Mos":
                checked_custom_classes += 1
                if custom_class not in class_parents:
                    failures.append(f"{rel} ({eid}): customClass '{custom_class}' (customModule=Mos) not found in Mos/ Swift sources")

            # Check 1: <customView customClass="X"> where X inherits from NSControl
            if el.tag == "customView" and custom_class and custom_class in class_parents:
                if inherits_from(custom_class, "NSControl"):
                    checked_custom_controls += 1
                    body = class_bodies.get(custom_class, "")
                    has_explicit_getter = bool(re.search(r"override\s+var\s+isEnabled\s*:\s*Bool\s*\{[^}]*\bget\b", body, re.S))
                    syncs_super_enabled = "super.isEnabled" in body
                    if not (has_explicit_getter and syncs_super_enabled):
                        failures.append(
                            f"{rel} ({eid}): <customView customClass=\"{custom_class}\"> inherits NSControl "
                            f"but does not back `override var isEnabled: Bool {{ get ... set ... }}` and sync `super.isEnabled`. "
                            f"NSControl.init(coder:) decodes isEnabled=false when archived as <customView>."
                        )

            # Check 2 & 3: connections inside element
            connections = el.find("connections")
            if connections is not None:
                for conn in connections:
                    if conn.tag == "action":
                        selector = conn.attrib.get("selector", "")
                        target_id = conn.attrib.get("target")
                        if not target_id or target_id not in id_map:
                            continue
                        t_tag, t_class, t_mod = id_map[target_id]
                        if not t_class or t_class == "NSResponder" or t_mod != "Mos":
                            continue
                        if selector in STANDARD_COCOA_ACTIONS:
                            continue
                        checked_actions += 1
                        method_name = selector.split(":")[0]
                        actions, _ = collect_methods_and_outlets(t_class, class_parents, class_bodies)
                        if method_name not in actions:
                            failures.append(
                                f"{rel} ({eid}): action selector '{selector}' targets {t_class} ({target_id}), "
                                f"but no `@IBAction`/`@objc func {method_name}` exists on {t_class}"
                            )
                    elif conn.tag == "outlet":
                        prop = conn.attrib.get("property", "")
                        if not custom_class or custom_module != "Mos" or prop in STANDARD_COCOA_OUTLETS:
                            continue
                        checked_outlets += 1
                        _, outlets = collect_methods_and_outlets(custom_class, class_parents, class_bodies)
                        if prop not in outlets:
                            failures.append(
                                f"{rel} ({eid}): outlet '{prop}' on {custom_class} has no matching `@IBOutlet var {prop}`"
                            )

    if failures:
        print(f"FAIL: Storyboard lint found {len(failures)} issue(s):")
        for msg in failures:
            print(f"  - {msg}")
        return 1

    print(
        f"PASS: Storyboard lint clean ({len(ib_files)} file(s), "
        f"{checked_custom_classes} custom classes, {checked_custom_controls} custom NSControl view(s), "
        f"{checked_actions} actions, {checked_outlets} outlets verified)."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
