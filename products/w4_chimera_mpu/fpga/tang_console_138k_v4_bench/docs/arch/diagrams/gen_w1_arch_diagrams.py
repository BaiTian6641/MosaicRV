#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Publication-Grade ISSCC / HotChips-Caliber SVG Diagram Generator for
W1-Chimera-MCU (MR-MCU-1) & Tang Console 138K v4 Modular Processor Framework.

Generates 4 vector SVG architecture diagrams matching and elevating the flagship
MosaicRV dark-mode technical aesthetic (products/w4_chimera_mpu/diagrams/w4_chimera_mpu_architecture.svg):
  1. 01_w1_mcu_soc_architecture.svg
  2. 02_w1_mcu_core_shared_backend_pipeline.svg
  3. 03_chimera_nano_microcode_frontend_flow.svg
  4. 04_memory_xip_l0_l2_ddr3_datapath.svg

Includes a strict programmatic geometry & XML QA gate (`--qa`) validating:
  - Well-formed XML parsing
  - Every <text> bounding box fits strictly inside its owning <rect> with padding
  - Zero <text>-on-<text> collisions across the entire canvas
  - All elements remain inside the SVG viewBox
"""

from __future__ import annotations

import argparse
import html
import os
import re
import sys
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Sequence, Tuple

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))

FONT_SANS = "Inter, -apple-system, BlinkMacSystemFont, 'SF Pro Display', 'Segoe UI', Roboto, Helvetica, Arial, sans-serif"
FONT_MONO = "'JetBrains Mono', 'SF Mono', Menlo, Consolas, 'Liberation Mono', monospace"

# Semantic color themes matching MosaicRV flagship dark-mode specification
THEMES: Dict[str, Dict[str, str]] = {
    "emerald": {
        "region_fill": "#0f231b",
        "region_stroke": "#245943",
        "card_fill": "url(#emerald-grad)",
        "card_stroke": "#34d399",
        "sub_fill": "#102b21",
        "sub_stroke": "#2a7357",
        "title": "#d1fae5",
        "body": "#a7f3d0",
        "muted": "#86efac",
        "accent": "#34d399",
    },
    "cyan": {
        "region_fill": "#0a1f2b",
        "region_stroke": "#165c75",
        "card_fill": "url(#innov-grad)",
        "card_stroke": "#22d3ee",
        "sub_fill": "#0d2a3a",
        "sub_stroke": "#0ea5e9",
        "title": "#67e8f9",
        "body": "#e0f2fe",
        "muted": "#bae6fd",
        "accent": "#22d3ee",
    },
    "blue": {
        "region_fill": "#101e33",
        "region_stroke": "#2c5282",
        "card_fill": "url(#blue-grad)",
        "card_stroke": "#60a5fa",
        "sub_fill": "#172d47",
        "sub_stroke": "#3b82f6",
        "title": "#eff6ff",
        "body": "#dbeafe",
        "muted": "#bfdbfe",
        "accent": "#60a5fa",
    },
    "violet": {
        "region_fill": "#1f152e",
        "region_stroke": "#5b3b8c",
        "card_fill": "url(#violet-grad)",
        "card_stroke": "#a78bfa",
        "sub_fill": "#281b3d",
        "sub_stroke": "#7c3aed",
        "title": "#f5f3ff",
        "body": "#ede9fe",
        "muted": "#ddd6fe",
        "accent": "#a78bfa",
    },
    "amber": {
        "region_fill": "#241a0d",
        "region_stroke": "#784e18",
        "card_fill": "url(#amber-grad)",
        "card_stroke": "#f59e0b",
        "sub_fill": "#36230d",
        "sub_stroke": "#b45309",
        "title": "#fff7ed",
        "body": "#ffedd5",
        "muted": "#fde68a",
        "accent": "#fbbf24",
    },
    "rose": {
        "region_fill": "#29131e",
        "region_stroke": "#832c4f",
        "card_fill": "url(#rose-grad)",
        "card_stroke": "#fb7185",
        "sub_fill": "#3b1728",
        "sub_stroke": "#be185d",
        "title": "#ffe4e6",
        "body": "#fecdd3",
        "muted": "#fda4af",
        "accent": "#fb7185",
    },
    "slate": {
        "region_fill": "#141b26",
        "region_stroke": "#475569",
        "card_fill": "url(#slate-grad)",
        "card_stroke": "#64748b",
        "sub_fill": "#1a2332",
        "sub_stroke": "#475569",
        "title": "#f8fafc",
        "body": "#e2e8f0",
        "muted": "#94a3b8",
        "accent": "#cbd5e1",
    },
}


@dataclass
class Box:
    x: float
    y: float
    w: float
    h: float
    label: str = ""

    @property
    def x2(self) -> float:
        return self.x + self.w

    @property
    def y2(self) -> float:
        return self.y + self.h

    @property
    def cx(self) -> float:
        return self.x + self.w * 0.5

    @property
    def cy(self) -> float:
        return self.y + self.h * 0.5


@dataclass
class TextRecord:
    text: str
    x: float
    y: float
    size: float
    anchor: str
    mono: bool
    weight: int
    owner: Optional[Box]
    bbox: Tuple[float, float, float, float]


def estimate_text_width(text: str, size: float, mono: bool = False, weight: int = 500) -> float:
    """Conservative CoreText / Inter / SF Mono width estimator for zero-clipping QA."""
    if mono:
        return len(text) * size * 0.615
    narrow = set("ilI1.,:;|!'`[]() ")
    wide = set("MWmw@#%&QGOD")
    units = 0.0
    for ch in text:
        if ch in narrow:
            units += 0.34
        elif ch in wide:
            units += 0.84
        elif ch in "★→←↓↑↔⇄• | —–×≤≥≠":
            units += 0.72
        elif ch.isupper():
            units += 0.68
        elif ch.isdigit():
            units += 0.59
        else:
            units += 0.54
    bold_factor = 1.045 if weight >= 700 else 1.0
    return units * size * bold_factor


class SvgCanvas:
    """Structured vector blueprint builder with automatic geometry QA tracking."""

    def __init__(self, width: int, height: int, title: str, subtitle: str, aria: str) -> None:
        self.width = width
        self.height = height
        self.title = title
        self.subtitle = subtitle
        self.aria = aria
        self.layers: Dict[str, List[str]] = {
            "bg": [],
            "regions": [],
            "cards": [],
            "wires": [],
            "labels": [],
            "overlay": [],
        }
        self.texts: List[TextRecord] = []
        self._init_chrome()

    def _defs(self) -> str:
        return """  <defs>
    <marker id="arr" viewBox="0 0 10 10" refX="8.6" refY="5" markerWidth="6.2" markerHeight="6.2" orient="auto-start-reverse">
      <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="#cbd5e1"/>
    </marker>
    <marker id="arr-cyan" viewBox="0 0 10 10" refX="8.6" refY="5" markerWidth="6.2" markerHeight="6.2" orient="auto-start-reverse">
      <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="#22d3ee"/>
    </marker>
    <marker id="arr-emerald" viewBox="0 0 10 10" refX="8.6" refY="5" markerWidth="6.2" markerHeight="6.2" orient="auto-start-reverse">
      <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="#34d399"/>
    </marker>
    <marker id="arr-blue" viewBox="0 0 10 10" refX="8.6" refY="5" markerWidth="6.2" markerHeight="6.2" orient="auto-start-reverse">
      <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="#60a5fa"/>
    </marker>
    <marker id="arr-amber" viewBox="0 0 10 10" refX="8.6" refY="5" markerWidth="6.2" markerHeight="6.2" orient="auto-start-reverse">
      <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="#fbbf24"/>
    </marker>
    <marker id="arr-violet" viewBox="0 0 10 10" refX="8.6" refY="5" markerWidth="6.2" markerHeight="6.2" orient="auto-start-reverse">
      <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="#a78bfa"/>
    </marker>
    <marker id="arr-rose" viewBox="0 0 10 10" refX="8.6" refY="5" markerWidth="6.2" markerHeight="6.2" orient="auto-start-reverse">
      <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="#fb7185"/>
    </marker>
    <filter id="glow-cyan" x="-6%" y="-8%" width="112%" height="116%">
      <feDropShadow dx="0" dy="0" stdDeviation="2.8" flood-color="#22d3ee" flood-opacity="0.30"/>
    </filter>
    <filter id="glow-amber" x="-6%" y="-8%" width="112%" height="116%">
      <feDropShadow dx="0" dy="0" stdDeviation="2.2" flood-color="#f59e0b" flood-opacity="0.20"/>
    </filter>
    <linearGradient id="bg-grad" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#0b0e14"/>
      <stop offset="100%" stop-color="#07090e"/>
    </linearGradient>
    <linearGradient id="innov-grad" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#0d2c3b"/>
      <stop offset="100%" stop-color="#091d29"/>
    </linearGradient>
    <linearGradient id="emerald-grad" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#143a2b"/>
      <stop offset="100%" stop-color="#0e291e"/>
    </linearGradient>
    <linearGradient id="blue-grad" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#27507e"/>
      <stop offset="100%" stop-color="#1b3a5d"/>
    </linearGradient>
    <linearGradient id="violet-grad" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#432869"/>
      <stop offset="100%" stop-color="#2e1b4a"/>
    </linearGradient>
    <linearGradient id="amber-grad" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#7c450f"/>
      <stop offset="100%" stop-color="#5d3209"/>
    </linearGradient>
    <linearGradient id="rose-grad" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#611f3b"/>
      <stop offset="100%" stop-color="#461529"/>
    </linearGradient>
    <linearGradient id="slate-grad" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#1f2939"/>
      <stop offset="100%" stop-color="#161f2c"/>
    </linearGradient>
    <pattern id="bg-grid" width="32" height="32" patternUnits="userSpaceOnUse">
      <path d="M 32 0 L 0 0 0 32" fill="none" stroke="#334155" stroke-width="0.6" stroke-opacity="0.16"/>
    </pattern>
  </defs>"""

    def _init_chrome(self) -> None:
        W, H = self.width, self.height
        self.layers["bg"].append(f'  <rect width="{W}" height="{H}" fill="url(#bg-grad)"/>')
        self.layers["bg"].append(f'  <rect width="{W}" height="{H}" fill="url(#bg-grid)"/>')
        # Subtle layered blueprint shell echoing w4_chimera_mpu_architecture.svg
        self.layers["bg"].append(
            f'  <rect x="28" y="22" width="{W - 44}" height="{H - 36}" rx="18" '
            f'fill="#0d1118" stroke="#1e293b" stroke-width="1.2"/>'
        )
        self.layers["bg"].append(
            f'  <rect x="18" y="14" width="{W - 44}" height="{H - 36}" rx="18" '
            f'fill="#121822" stroke="#475569" stroke-width="1.6"/>'
        )
        # Header divider line
        self.layers["bg"].append(
            f'  <line x1="34" y1="84" x2="{W - 42}" y2="84" stroke="#253245" stroke-width="1.2"/>'
        )
        header_box = Box(22, 16, W - 52, 66, "header")
        self.text(36, 44, self.title, size=19.5, weight=700, fill="#f8fafc", owner=header_box, layer="overlay")
        self.text(36, 67, self.subtitle, size=11.0, weight=500, fill="#94a3b8", owner=header_box, layer="overlay")

    def add_kpi_pills(self, pills: Sequence[Tuple[str, str]]) -> None:
        """Draw right-aligned KPI pills in the header bar. Each item is (text, theme_name)."""
        x_right = self.width - 44
        y = 30.0
        h = 28.0
        gap = 10.0
        for label, theme_name in reversed(pills):
            th = THEMES[theme_name]
            is_innov = theme_name == "cyan"
            w = max(116.0, estimate_text_width(label, 10.6, mono=False, weight=700) + 26.0)
            x = x_right - w
            filt = ' filter="url(#glow-cyan)"' if is_innov else ""
            fill = "#0c2836" if is_innov else th["sub_fill"]
            self.layers["overlay"].append(
                f'  <rect x="{x:.1f}" y="{y:.1f}" width="{w:.1f}" height="{h:.1f}" rx="14" '
                f'fill="{fill}" stroke="{th["accent"]}" stroke-width="1.3"{filt}/>'
            )
            self.text(
                x + w * 0.5,
                y + 18.0,
                label,
                size=10.4,
                weight=700,
                fill=th["title"],
                anchor="middle",
                owner=Box(x, y, w, h, f"pill:{label}"),
                layer="overlay",
            )
            x_right = x - gap

    def add_legend_strip(self, items: Sequence[Tuple[str, str]], right_note: str) -> None:
        """Draw a crisp bottom semantic legend bar."""
        y = self.height - 52
        w = self.width - 76
        box = Box(36, y, w, 26, "legend")
        self.layers["overlay"].append(
            f'  <rect x="{box.x:.1f}" y="{box.y:.1f}" width="{box.w:.1f}" height="{box.h:.1f}" rx="6" '
            f'fill="#0d131c" stroke="#263447" stroke-width="1.1"/>'
        )
        cx = box.x + 14
        for theme_name, label in items:
            th = THEMES[theme_name]
            filt = ' filter="url(#glow-cyan)"' if theme_name == "cyan" else ""
            self.layers["overlay"].append(
                f'  <rect x="{cx:.1f}" y="{y + 7:.1f}" width="12" height="12" rx="3" '
                f'fill="{th["sub_fill"]}" stroke="{th["accent"]}" stroke-width="1.4"{filt}/>'
            )
            tx = cx + 18
            self.text(tx, y + 16.5, label, size=9.4, weight=600, fill="#cbd5e1", owner=box, layer="overlay")
            cx = tx + estimate_text_width(label, 9.4, weight=600) + 18
        self.text(
            box.x2 - 12,
            y + 16.5,
            right_note,
            size=9.2,
            weight=500,
            fill="#94a3b8",
            anchor="end",
            mono=True,
            owner=box,
            layer="overlay",
        )

    def text(
        self,
        x: float,
        y: float,
        content: str,
        size: float = 10.5,
        weight: int = 500,
        fill: str = "#e2e8f0",
        anchor: str = "start",
        mono: bool = False,
        owner: Optional[Box] = None,
        layer: str = "labels",
    ) -> None:
        fam = FONT_MONO if mono else FONT_SANS
        esc = html.escape(content)
        self.layers[layer].append(
            f'  <text x="{x:.1f}" y="{y:.1f}" font-family="{fam}" font-size="{size:.1f}" '
            f'font-weight="{weight}" fill="{fill}" text-anchor="{anchor}">{esc}</text>'
        )
        tw = estimate_text_width(content, size, mono=mono, weight=weight)
        if anchor == "middle":
            x1, x2 = x - tw * 0.5, x + tw * 0.5
        elif anchor == "end":
            x1, x2 = x - tw, x
        else:
            x1, x2 = x, x + tw
        y1 = y - size * 0.82
        y2 = y + size * 0.24
        self.texts.append(TextRecord(content, x, y, size, anchor, mono, weight, owner, (x1, y1, x2, y2)))

    def region(
        self,
        x: float,
        y: float,
        w: float,
        h: float,
        title: str,
        subtitle: str = "",
        theme: str = "slate",
        innov: bool = False,
        dashed: bool = False,
        badge: str = "",
    ) -> Box:
        th = THEMES[theme]
        b = Box(x, y, w, h, title)
        stroke = "#22d3ee" if innov else th["region_stroke"]
        sw = "2.0" if innov else "1.4"
        filt = ' filter="url(#glow-cyan)"' if innov else ""
        dash = ' stroke-dasharray="6,4"' if dashed else ""
        fill = "url(#innov-grad)" if innov else th["region_fill"]
        self.layers["regions"].append(
            f'  <rect x="{x:.1f}" y="{y:.1f}" width="{w:.1f}" height="{h:.1f}" rx="12" '
            f'fill="{fill}" stroke="{stroke}" stroke-width="{sw}"{dash}{filt}/>'
        )
        self.text(x + 14, y + 22, title, size=13.0, weight=700, fill=th["title"], owner=b, layer="regions")
        if subtitle:
            self.text(x + 14, y + 37, subtitle, size=9.6, weight=500, fill=th["muted"], owner=b, layer="regions")
        if badge:
            bw = max(86.0, estimate_text_width(badge, 9.0, mono=True, weight=700) + 18.0)
            bx = x + w - bw - 12
            by = y + 9
            self.layers["regions"].append(
                f'  <rect x="{bx:.1f}" y="{by:.1f}" width="{bw:.1f}" height="20" rx="10" '
                f'fill="#0b131e" stroke="{th["accent"]}" stroke-width="1.1"/>'
            )
            self.text(
                bx + bw * 0.5,
                by + 13.5,
                badge,
                size=8.8,
                weight=700,
                fill=th["title"],
                anchor="middle",
                mono=True,
                owner=Box(bx, by, bw, 20, f"badge:{badge}"),
                layer="regions",
            )
        return b

    def card(
        self,
        x: float,
        y: float,
        w: float,
        h: float,
        title: str,
        lines: Sequence[Tuple[str, bool, Optional[str]]] = (),
        theme: str = "slate",
        innov: bool = False,
        sub: bool = False,
        title_size: float = 11.2,
        body_size: float = 9.2,
        align: str = "middle",
        valign: str = "middle",
        tag: str = "",
        tag_theme: Optional[str] = None,
    ) -> Box:
        """Draw a crisp module card with vertically centered or top-aligned text and optional corner pill."""
        th = THEMES[theme]
        b = Box(x, y, w, h, title)
        fill = "url(#innov-grad)" if innov else (th["sub_fill"] if sub else th["card_fill"])
        stroke = "#22d3ee" if innov else (th["sub_stroke"] if sub else th["card_stroke"])
        sw = "1.8" if innov else "1.25"
        filt = ' filter="url(#glow-cyan)"' if innov else ""
        self.layers["cards"].append(
            f'  <rect x="{x:.1f}" y="{y:.1f}" width="{w:.1f}" height="{h:.1f}" rx="7" '
            f'fill="{fill}" stroke="{stroke}" stroke-width="{sw}"{filt}/>'
        )

        # Optional top-right inline tag pill (e.g., "1-cyc", "16 DSPs")
        tag_reserve_top = 0.0
        if tag:
            tth = THEMES[tag_theme or theme]
            tw = max(48.0, estimate_text_width(tag, 8.3, mono=True, weight=700) + 14.0)
            tx = x + w - tw - 7
            ty = y + 6
            self.layers["cards"].append(
                f'  <rect x="{tx:.1f}" y="{ty:.1f}" width="{tw:.1f}" height="16.5" rx="8" '
                f'fill="#0a111a" stroke="{tth["accent"]}" stroke-width="1.0"/>'
            )
            self.text(
                tx + tw * 0.5,
                ty + 11.4,
                tag,
                size=8.2,
                weight=700,
                fill=tth["title"],
                anchor="middle",
                mono=True,
                owner=Box(tx, ty, tw, 16.5, f"tag:{tag}"),
                layer="labels",
            )
            if align == "middle":
                tag_reserve_top = 16.0 if h <= 76 else 13.0

        n_body = len(lines)
        title_lh = title_size + 4.4
        body_lh = body_size + 4.5
        total_h = title_lh + n_body * body_lh
        avail_y = y + tag_reserve_top
        avail_h = h - tag_reserve_top
        if valign == "top":
            top_y = y + 11.0
        else:
            top_y = avail_y + max(5.0, (avail_h - total_h) * 0.5)

        tx_pos = (x + w * 0.5) if align == "middle" else (x + 11.0)
        t_anchor = "middle" if align == "middle" else "start"
        cur_y = top_y + title_size * 0.92
        self.text(
            tx_pos,
            cur_y,
            title,
            size=title_size,
            weight=700,
            fill="#67e8f9" if innov else th["title"],
            anchor=t_anchor,
            owner=b,
            layer="labels",
        )
        cur_y += title_lh
        for line_txt, is_mono, color_ovr in lines:
            col = color_ovr or (th["muted"] if is_mono else th["body"])
            self.text(
                tx_pos,
                cur_y,
                line_txt,
                size=body_size,
                weight=600 if (color_ovr == "#67e8f9" or color_ovr == "#fde68a") else 500,
                fill=col,
                anchor=t_anchor,
                mono=is_mono,
                owner=b,
                layer="labels",
            )
            cur_y += body_lh
        return b

    def wire(
        self,
        pts: Sequence[Tuple[float, float]],
        color: str = "#cbd5e1",
        width: float = 1.6,
        end_arrow: Optional[str] = "arr",
        start_arrow: Optional[str] = None,
        dashed: bool = False,
        label: str = "",
        label_pos: Optional[Tuple[float, float]] = None,
        label_color: Optional[str] = None,
        label_mono: bool = True,
    ) -> None:
        pts_str = " ".join(f"{px:.1f},{py:.1f}" for px, py in pts)
        m_end = f' marker-end="url(#{end_arrow})"' if end_arrow else ""
        m_start = f' marker-start="url(#{start_arrow})"' if start_arrow else ""
        dash = ' stroke-dasharray="5,3.5"' if dashed else ""
        self.layers["wires"].append(
            f'  <polyline points="{pts_str}" fill="none" stroke="{color}" stroke-width="{width:.1f}" '
            f'stroke-linejoin="round" stroke-linecap="round"{dash}{m_start}{m_end}/>'
        )
        if label:
            if label_pos is None:
                mid = len(pts) // 2
                lx = (pts[mid - 1][0] + pts[mid][0]) * 0.5
                ly = (pts[mid - 1][1] + pts[mid][1]) * 0.5
            else:
                lx, ly = label_pos
            lw = estimate_text_width(label, 8.4, mono=label_mono, weight=600) + 12.0
            lh = 15.0
            pill = Box(lx - lw * 0.5, ly - lh * 0.5, lw, lh, f"wlbl:{label}")
            self.layers["labels"].append(
                f'  <rect x="{pill.x:.1f}" y="{pill.y:.1f}" width="{pill.w:.1f}" height="{pill.h:.1f}" rx="4" '
                f'fill="#0c121b" stroke="{color}" stroke-opacity="0.55" stroke-width="0.9"/>'
            )
            self.text(
                lx,
                ly + 3.0,
                label,
                size=8.3,
                weight=600,
                fill=label_color or color,
                anchor="middle",
                mono=label_mono,
                owner=pill,
                layer="labels",
            )

    def render(self) -> str:
        out = [
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {self.width} {self.height}" '
            f'width="{self.width}" height="{self.height}" role="img" aria-label="{html.escape(self.aria)}">'
        ]
        out.append(self._defs())
        for key in ("bg", "regions", "cards", "wires", "labels", "overlay"):
            out.extend(self.layers[key])
        out.append("</svg>\n")
        return "\n".join(out)

    def run_qa(self, filename: str) -> List[str]:
        issues: List[str] = []
        svg_str = self.render()
        # 1. Valid XML
        try:
            ET.fromstring(svg_str)
        except ET.ParseError as exc:
            issues.append(f"{filename}: XML parse error: {exc}")
            return issues

        # 2. Containment & ViewBox checks
        for rec in self.texts:
            x1, y1, x2, y2 = rec.bbox
            if x1 < 4 or y1 < 4 or x2 > self.width - 4 or y2 > self.height - 4:
                issues.append(f"{filename}: Text out of viewBox: '{rec.text}' bbox={rec.bbox}")
            if rec.owner is not None:
                o = rec.owner
                pad_x = 3.0
                pad_y = 1.5
                if x1 < o.x + pad_x - 0.5 or x2 > o.x2 - pad_x + 0.5 or y1 < o.y + pad_y - 0.5 or y2 > o.y2 - pad_y + 0.5:
                    issues.append(
                        f"{filename}: Text overflow in [{o.label}]: '{rec.text}' "
                        f"txt=({x1:.1f},{y1:.1f},{x2:.1f},{y2:.1f}) box=({o.x:.1f},{o.y:.1f},{o.x2:.1f},{o.y2:.1f})"
                    )

        # 3. Pairwise text-on-text collision check
        n = len(self.texts)
        for i in range(n):
            a = self.texts[i]
            ax1, ay1, ax2, ay2 = a.bbox
            for j in range(i + 1, n):
                b = self.texts[j]
                bx1, by1, bx2, by2 = b.bbox
                # Shrink slightly (1.2px) to allow tight vertical line spacing without false positives
                if ax1 + 1.2 < bx2 - 1.2 and ax2 - 1.2 > bx1 + 1.2 and ay1 + 1.2 < by2 - 1.2 and ay2 - 1.2 > by1 + 1.2:
                    issues.append(
                        f"{filename}: Text collision: '{a.text}' ({ax1:.1f},{ay1:.1f},{ax2:.1f},{ay2:.1f}) "
                        f"vs '{b.text}' ({bx1:.1f},{by1:.1f},{bx2:.1f},{by2:.1f})"
                    )
        return issues


# =============================================================================
# DIAGRAM 01: Full W1-MCU / Tang Console 138K v4 SoC & Peripheral Architecture
# =============================================================================
def build_diagram_01() -> SvgCanvas:
    c = SvgCanvas(
        1760,
        1140,
        "W1.5-Chimera-MCU / Tang Console 138K v4.6 — Modular SoC Architecture",
        "High-Issue 4-Ent Sliding Chimera-FE (3-Op/2-µop) • Core-Internal Hybrid 2+2K L0/DTCM • Zero-Inversion 64K L2 (WBB+PF) • Disagg VPU/FPU",
        "W1.5-Chimera-MCU and Tang Console 138K v4.6 Full SoC and Peripheral Architecture",
    )
    c.add_kpi_pills([
        ("★ Cyan Border = MosaicRV Innovation", "cyan"),
        ("10.000 MHz | 5/5 Clocks 0 TNS", "emerald"),
        ("101.0K Logic | 260 BSRAM | 24 DSP", "violet"),
        ("0-Inv L2 (WBB+PF) + Core L0/DTCM", "amber"),
    ])

    # ---- Top-Left: Hard PLL & Clocking ----
    r_clk = c.region(
        36, 98, 294, 376,
        "Clocking & Reset",
        "GW5AST-138B Hard PLL_L[0] + PLL_INIT",
        theme="slate",
        badge="5 Clocks",
    )
    c.card(50, 148, 266, 52, "Board Oscillator (V22)", [("50.000 MHz (Fmax 216.3M) -> 1250M VCO", True, None)], theme="slate", sub=True)
    c.card(50, 208, 266, 56, "clk_sys_pll (ODIV0 = 125)", [("10.000 MHz (Fmax 10.00M) | Core/AXI", True, "#6ee7b7")], theme="emerald", sub=True, tag="100.0 ns")
    c.card(50, 272, 266, 52, "clk_usb_48m (ODIV1 = 26)", [("48.077 MHz (Fmax 76.2M) | USB 1.1 FS", True, None)], theme="blue", sub=True)
    c.card(50, 332, 266, 58, "DDR3 PHY / UI Clocks (ODIV2 = 4)", [("ddr_mem_clk 312.5 MHz (DDR3-625)", True, "#fde68a"), ("ddr_ui_clk 78.125 MHz (Fmax 100.2M)", True, None)], theme="amber", sub=True)
    c.card(50, 398, 266, 62, "Reset & Async CDC", [("255-cyc POR + 2s Dual-Button Soft-Reset", False, None), ("2-FF Toggle CDC (Core <-> DDR3/USB)", True, "#cbd5e1")], theme="rose", sub=True)

    # ---- Top-Right: Layer 1 Modular MCU Core ----
    r_core = c.region(
        352, 98, 1368, 376,
        "Layer 1: Modular W1.5-MCU Core (rtl/mcu_core/ | mcu_core_top | 112 Syn BSRAM)",
        "Dual-Issue RV64IMACBF+Zfh+Zicond + Core-Internal Hybrid L0/DTCM + Disagg VPU/FPU + 3-Op/2-µop Chimera-FE • MISA 0x8000_0000_0000_1127",
        theme="blue",
        badge="R01 == 0",
    )

    # Core Col A: Fetch + L1 I$ + BPU
    c_if = c.card(
        368, 148, 294, 88,
        "mcu_if_stage (IF1 / IF2)",
        [
            ("0-Bubble IF1 BPU Taken Redirect!", False, "#6ee7b7"),
            ("4-Beat AXI4 AR/R I$ Refill + Guest IBUF", True, None),
        ],
        theme="emerald",
        tag="6-Stage",
    )
    c_ic = c.card(
        368, 246, 294, 102,
        "★ mcu_icache_32k (32 KiB L1 I$)",
        [
            ("1024 × 32B Direct-Mapped | 17 BSRAMs", True, "#fde68a"),
            ("1-cyc Hit (80 MB/s) | 1c FENCE.I | PMU", False, None),
            ("Backed by 32 KiB 2-Way XIP$ + Prefetch", False, "#bae6fd"),
        ],
        theme="amber",
        innov=True,
        tag="1-cyc Hit",
        tag_theme="amber",
    )
    c_bpu = c.card(
        368, 358, 294, 102,
        "mcu_bpu (Shared Native + Guest)",
        [
            ("2W 512-BTB (56b) + TAGE-Lite (16b GHR)", True, None),
            ("64-iBTB | 0c Hit | 2-Deep Guest Spec", False, "#6ee7b7"),
            ("8-RAS (Native+Thumb2) | 94.7–99.9%", True, "#a7f3d0"),
        ],
        theme="emerald",
        sub=True,
        tag="9 BSRAMs",
    )

    # Core Col B: Chimera-Nano Microcoded FE
    r_chim = c.region(
        694, 146, 360, 314,
        "★ Chimera-Nano Frontend",
        "4-Ent Sliding gbuf_q -> 3-Op/2-µop P0+P1 (22 Syn BS | 0 ALU)",
        theme="cyan",
        innov=True,
        badge="mode_key!=0",
    )
    c.card(
        708, 192, 332, 34,
        "mode_key == 0: 0c Bypass (ICG_EN=0 FPGA / 2× ICG 55nm)",
        [],
        theme="emerald",
        sub=True,
        title_size=9.1,
    )
    c_nano = c.card(
        708, 234, 332, 82,
        "mosaic_chimera_nano_mcu_fe (Unmodified)",
        [
            ("2× 256×64 LUT+TPL SRAM | 16×48b C-Stack", True, None),
            ("R16 Castagnoli CRC-32C Fail-Closed Lifecycle", False, "#fde68a"),
        ],
        theme="cyan",
        sub=True,
        tag="19.09 kGE",
    )
    c_uoc = c.card(
        708, 324, 332, 58,
        "mcu_bsram_uoc (2W Paired DµC)",
        [("10 BS FPGA / 20 BS ASIC | Cached br/else", True, None)],
        theme="cyan",
        sub=True,
        align="start",
        tag="2-Wide",
    )
    c_seq = c.card(
        708, 390, 332, 58,
        "mcu_chimera_ucode_seq + gbuf_q[0..3]",
        [("Peak 3-Op/2-µop | 2W Call | 0c Elide | Non-Drain", True, "#6ee7b7")],
        theme="cyan",
        sub=True,
        align="start",
        tag="3-Op/2-µop",
    )

    # Core Col C: Unified Shared RV64IMACBFV Backend
    r_be = c.region(
        1086, 146, 618, 314,
        "ONE Unified Shared RV64IMACBFV Backend",
        "Native + Disagg Scalar FP + Pipelined Guest µops Share 100% of Execution Silicon",
        theme="blue",
        badge="0 Dup Pipes",
    )
    c_rf = c.card(
        1100, 192, 304, 80,
        "★ Banked u_id_rf + 32×64b FPR",
        [
            ("16× SDPX9B 4R2W (Full 16B P1!) + 12× FPR", True, "#67e8f9"),
            ("32b FP Scoreboard + 0c Load-Use EX Bypass", False, None),
        ],
        theme="cyan",
        innov=True,
        tag="28 BSRAMs",
    )
    c_ex = c.card(
        1100, 280, 304, 84,
        "u_ex_stage + In-Pipe MulDiv",
        [
            ("2× mosaic_alu + 1-µop Shift-Carry NZCV", False, None),
            ("In-Pipe 2-cyc 16-DSP MUL & DIV (0 Flush!)", True, "#ddd6fe"),
        ],
        theme="blue",
        tag="16 DSPs",
        tag_theme="violet",
    )
    c_lsu = c.card(
        1100, 372, 304, 76,
        "★ u_lsu_1p5 + Core-Internal L0/DTCM",
        [
            ("mosaic_tile_l0: 2K L0 (1.25c) + 2K DTCM (0m!)", False, "#67e8f9"),
            ("0x4003_F000 | 0-Stall STB->LD | 66b I08 Guard", True, "#fda4af"),
        ],
        theme="cyan",
        innov=True,
        tag="32 BSRAM",
        tag_theme="emerald",
    )
    c_vpu = c.card(
        1418, 192, 272, 122,
        "★ Disagg Dual-Lane VPU/FPU",
        [
            ("Lane0+1: 2×FP32 FMA/c (3.52x) + SRT4 Div", False, "#6ee7b7"),
            ("8× DSPs (4 Int + 2×2 FP) | 4× SDPX9B VRF", True, "#fde68a"),
            ("RV64F+Zfh+Zfbfmin + RVV128 + Wasm f32", True, None),
            ("10/10 Audit PASS | 32.5x FP32 FIR!", False, "#67e8f9"),
        ],
        theme="violet",
        innov=True,
        tag="8 DSPs",
    )
    c_csr = c.card(
        1418, 324, 272, 124,
        "mcu_csr_pmu_trap + Power",
        [
            ("M-Mode + FP/V + Power (0x7C0..0x7E1)", True, None),
            ("mstatus.FS/VS/SD + 0x7DF/7E0/7E1 PMUs", False, "#fde68a"),
            ("I16 Guest WDT (mcause=26) + SRAM Sleep", True, "#fda4af"),
            ("MEI > MSI > MTI -> 0-cyc Bank-0 Preempt", False, None),
        ],
        theme="rose",
        tag="FreeRTOS",
    )

    # Core internal wires
    c.wire([(662, 188), (694, 188)], color="#34d399", width=1.8, end_arrow="arr-emerald")
    c.wire([(662, 212), (682, 212), (682, 276), (708, 276)], color="#22d3ee", width=1.6, end_arrow="arr-cyan")
    c.wire([(1054, 232), (1098, 232)], color="#22d3ee", width=2.0, end_arrow="arr-cyan", label="2W µop", label_pos=(1075, 212))
    c.wire([(1252, 272), (1252, 280)], color="#60a5fa", width=1.5, end_arrow="arr-blue")
    c.wire([(1252, 364), (1252, 372)], color="#60a5fa", width=1.5, end_arrow="arr-blue")
    c.wire([(1404, 250), (1418, 250)], color="#a78bfa", width=1.5, end_arrow="arr-violet")
    c.wire([(1404, 408), (1418, 408)], color="#fb7185", width=1.4, end_arrow="arr-rose")
    c.wire([(330, 236), (352, 236)], color="#34d399", width=1.6, end_arrow="arr-emerald")

    # ---- Middle Horizontal Spine: Split-Channel AXI4 Smart Hub Crossbar ----
    c_wb = c.card(
        36, 498, 1684, 54,
        "★ tang_axi4_smart_hub — Split-Channel 3×4 AXI4 Smart Hub (AR/R Decoupled from AW/W/B | 256-Bit L2→Core-L0 Fast-Path)",
        [("Masters: M0 I-Cache 4-Beat AR/R | M1 Core LSU/STB Split R/W | M2 ST7735S Priority DMA  •  Slaves: L2/DDR3, XIP$, BRAM, MMIO/WB Sub-Bridge", True, "#bae6fd")],
        theme="cyan",
        innov=True,
        title_size=11.3,
        body_size=9.0,
    )
    # Core LSU -> AXI4 Smart Hub
    c.wire([(1252, 448), (1252, 498)], color="#22d3ee", width=2.2, start_arrow="arr-cyan", end_arrow="arr-cyan", label="M0/M1: AXI4 + 256b Fill", label_pos=(1154, 482))
    # Port-A direct BRAM fast path (routed cleanly via y=478 & left x=22 gutter outside Layer 2!)
    c.wire([(368, 174), (344, 174), (344, 478), (22, 478), (22, 678), (52, 678)], color="#34d399", width=1.8, end_arrow="arr-emerald", dashed=True, label="Port-A 64b IF (0-wait)", label_pos=(190, 478))

    # ---- Bottom Left: Layer 2 Off-Core Memory & XIP Subsystem (ZERO L0 Here!) ----
    r_mem = c.region(
        36, 588, 1084, 486,
        "Layer 2: Off-Core Memory, 32K XIP$ & 64K Zero-Inv L2 (rtl/mem/)",
        "Unified 32K XIP$ + Prefetch | 64K Zero-Inv WB L2 (WBB+PF) | L0/DTCM Inside u_cpu!",
        theme="amber",
        badge="77 Mem (260 PnR)",
    )

    # Row 1: I-Side Boot & 32 KiB Hardware XIP Cache + Prefetcher
    c_bram = c.card(
        52, 638, 286, 128,
        "tang_bram_bootrom (Stage-0)",
        [
            ("16 KiB (8 DPB): 1.8K Stage-0 + RAM", True, "#fde68a"),
            ("0x8000_0000..3FFF (.data/.bss/STG0)", True, None),
            ("Port-A: 0-wait IF | Port-B: AXI4 R/W", False, None),
            ("MRV4 Verify + UART Rescue Fallback", False, "#a7f3d0"),
        ],
        theme="emerald",
        tag="8 DPB",
        tag_theme="emerald",
    )
    c_xip = c.card(
        368, 638, 378, 128,
        "★ tang_xip_cache_prefetch (32K 2-Way)",
        [
            ("512 Sets × 2 Ways × 32B | 19 BSRAMs (1-cyc Hit!)", True, "#67e8f9"),
            ("Serves BOTH I$ Refills & D-Side .rodata Loads!", False, "#6ee7b7"),
            ("Autonomous L+1 (+32B) CS#-Held Stream Prefetch", False, None),
            ("{gen8, pref, tag9} BSRAM Tags | 64b XIP$ PMUs", True, "#fde68a"),
        ],
        theme="cyan",
        innov=True,
        tag="1-cyc XIP$",
    )
    c_w25 = c.card(
        776, 638, 328, 128,
        "tang_spi_flash + Winbond W25Q64",
        [
            ("8 MiB SPI NOR | 5.00 MHz Seq Burst", True, "#fde68a"),
            ("0x00_0000..57_FFFF: .fs (5.04 MiB)", True, None),
            ("0x58_0000: CHM5 Wasm (0x2058_0000)", True, "#a7f3d0"),
            ("0x60_0000: MRV4 FW 270K (0x2060_0000)", True, "#67e8f9"),
        ],
        theme="amber",
        sub=True,
        tag="SPI Mode-0",
    )

    # Row 2: Off-Core D-Side Hierarchy (ONLY L2 -> EMIF -> DDR3; L0 is STRICTLY inside Layer 1 u_cpu!)
    c_l2 = c.card(
        52, 822, 380, 234,
        "★ tang_l2_cache_64k (Zero-Inv + WBB + PF)",
        [
            ("64 KiB Direct-Mapped WB L2 (2048 × 32B | 34 BSRAM)", True, "#fde68a"),
            ("0-cyc Miss Launch in ST_TAG_CHK (T3 == T1 >64K!)", True, "#6ee7b7"),
            ("1-Entry Non-Blocking Victim WBB (Demand Read First!)", False, "#67e8f9"),
            ("Single-Beat Read/Write Bypass (Skips ST_RSP_R: -1c)", False, None),
            ("Confidence-Filtered Stride Prefetch (1.27x vs T1 >64K)", False, "#a7f3d0"),
            ("Direct 256b Wide Fill to Core-Internal u_lsu_1p5 L0", False, "#bae6fd"),
            ("Config L2_LAT (def 5) | 64b L2 & DDR3 Burst PMUs", True, None),
        ],
        theme="amber",
        innov=True,
        align="start",
        tag="0-Inv + WBB",
    )
    c_emif = c.card(
        466, 822, 312, 234,
        "tang_ddr3_subsys (EMIF v5.9)",
        [
            ("Gowin DDR3 EMIF v5.9 | 16 BSRAMs", True, "#fde68a"),
            ("256-bit (32B) Native BL8 (1 Burst/Line!)", True, "#6ee7b7"),
            ("Glitch-Free 2-FF Req/Ack Toggle CDC:", False, None),
            ("clk_sys_pll 10.000M <-> 78.125M UI", True, "#67e8f9"),
            ("ddr_mem_clk 312.5 MHz (DDR3-625 PHY)", True, None),
            ("2-Button Sync Soft-Reset Safe", False, None),
            ("Direct Demand Servicing from 0-Inv L2", False, "#cbd5e1"),
        ],
        theme="amber",
        sub=True,
        tag="256b CDC",
    )
    c_ddr = c.card(
        812, 822, 292, 234,
        "1 GiB Physical DDR3 SDRAM",
        [
            ("2× SK hynix H5TQ4G63EFR-RDC", True, "#fde68a"),
            ("0x4000_0000..0x7FFF_FFFF (32b DQ)", True, None),
            ("FB0/1 | Pre/Post Security Canaries", False, None),
            ("64K I08 Guest Arena | 256K GBA", False, None),
            ("1.5 MiB FreeRTOS heap_4 | 512K wasm3", False, None),
            ("1 MiB Cache-Stress Sweep (0-Inv OK!)", False, "#6ee7b7"),
            ("0x4003_F000 DTCM -> Inside Core L0!", True, "#67e8f9"),
        ],
        theme="slate",
        tag="1 GiB",
        tag_theme="amber",
    )

    # Memory Subsystem Interconnect Wires (zero text crossings; AXI4 BRAM uses x=29 outer channel!)
    c.wire([(112, 552), (112, 578), (29, 578), (29, 708), (52, 708)], color="#34d399", width=1.6, start_arrow="arr-emerald", end_arrow="arr-emerald", label="AXI4 BRAM", label_pos=(112, 565))
    c.wire([(726, 552), (726, 638)], color="#22d3ee", width=1.8, start_arrow="arr-cyan", end_arrow="arr-cyan", label="AXI4 XIP$", label_pos=(678, 570))
    c.wire([(746, 702), (776, 702)], color="#fbbf24", width=1.8, start_arrow="arr-amber", end_arrow="arr-amber")
    # AXI4 Hub -> L2 DIRECTLY (routed cleanly down x=761 gutter clear of Layer 2 header!)
    c.wire([(761, 552), (761, 794), (242, 794), (242, 822)], color="#fbbf24", width=2.0, start_arrow="arr-amber", end_arrow="arr-amber", label="AXI4 SLV0 + 256b Fill (0x4000_* -> L2)", label_pos=(500, 794))
    c.wire([(432, 939), (466, 939)], color="#fbbf24", width=2.2, start_arrow="arr-amber", end_arrow="arr-amber", label="256b", label_pos=(449, 916))
    c.wire([(778, 939), (812, 939)], color="#cbd5e1", width=2.2, start_arrow="arr", end_arrow="arr", label="32b", label_pos=(795, 916))

    # ---- Bottom Right: Layer 3 SoC Peripherals & RTOS ----
    r_soc = c.region(
        1140, 588, 580, 486,
        "Layer 3: Board Peripherals & RTOS Control (rtl/soc/)",
        "MMIO Slaves (0x0200_0000, 0x1000..0x1005) + Priority DMA Master + IRQs",
        theme="slate",
        badge="6 Peripheral Blocks",
    )
    c.card(
        1156, 638, 266, 126,
        "CLINT Timer & IPI",
        [
            ("0x0200_0000 (SLV_CLINT)", True, "#fda4af"),
            ("mtime (+0xBFF8) | mtimecmp (+0x4000)", True, None),
            ("1.000 ms (10,000 cyc) FreeRTOS Tick", False, None),
            ("Drives MTI (7) & MSIP/MSI (3)", False, "#fecdd3"),
        ],
        theme="rose",
        tag="1 kHz Tick",
    )
    c.card(
        1438, 638, 266, 126,
        "Cache, XIP$ & Hub PMU MMIO",
        [
            ("0x1005_0000 (SLV_L0)", True, "#fde68a"),
            ("+0x00..70: L0/L2 Ctrl, Flush & PMUs", True, None),
            ("+0x78..A0: 64b I$ & XIP$ Hits/Pref", True, "#67e8f9"),
            ("+0xA8..B8: AXI4 SmartHub Txns/Errs/TO", True, "#6ee7b7"),
        ],
        theme="amber",
        sub=True,
        tag="64b PMUs",
    )
    c.card(
        1156, 780, 266, 126,
        "Unified Console Tee",
        [
            ("0x1000_0000 (SLV_CONSOLE)", True, None),
            ("tang_uart_console (115200 8N1 U15/V14)", False, None),
            ("tang_usb_cdc_soft (12 Mbps USB FS)", False, None),
            ("Simultaneous UART + USB TX/RX Tee", True, "#cbd5e1"),
        ],
        theme="slate",
        sub=True,
        tag="UART+USB",
    )
    c.card(
        1438, 780, 266, 126,
        "ST7735S SPI LCD + DMA",
        [
            ("0x1001_0000 (SLV_LCD + Master M2)", True, "#ddd6fe"),
            ("128×160 RGB565 | col_off=2, row_off=1", True, None),
            ("Double-Buffered 64b AXI4 DMA Streamer", False, None),
            ("Gap-Free 5.00 MHz SPI | LE->BE Swap", False, None),
        ],
        theme="violet",
        tag="AXI4 M2",
    )
    c.card(
        1156, 922, 266, 134,
        "GPIO Buttons & 8-LED PMOD1",
        [
            ("0x1002_0000 (SLV_GPIO)", True, None),
            ("Debounced AA13 / AB13 + Edge MEI IRQ", False, None),
            ("2.0s Dual-Button Sync Soft-Reset", False, "#fda4af"),
            ("PMOD1 8-LED PWM | BOARD_ID TC138KNA", True, None),
        ],
        theme="slate",
        sub=True,
        tag="MEI IRQ",
    )
    c.card(
        1438, 922, 266, 134,
        "Dual WS2812 RGB Controller",
        [
            ("0x1003_0000 (SLV_WS2812)", True, "#a7f3d0"),
            ("Hardware 800 kHz NZR (Pin J16)", True, None),
            ("LED0: Container Security Health", False, None),
            ("LED1: FreeRTOS Real-Time Heartbeat", False, None),
        ],
        theme="emerald",
        sub=True,
        tag="800 kHz",
    )

    # Hub -> Peripherals (MMIO/WB Sub-Bridge), DMA M2 -> Hub, IRQs -> Core
    c.wire([(1360, 552), (1360, 588)], color="#cbd5e1", width=1.8, start_arrow="arr", end_arrow="arr", label="MMIO/WB", label_pos=(1304, 570))
    c.wire([(1570, 588), (1570, 552)], color="#a78bfa", width=2.0, end_arrow="arr-violet", label="M2: LCD DMA", label_pos=(1632, 570))
    c.wire([(1720, 680), (1732, 680), (1732, 482), (1600, 482), (1600, 448)], color="#fb7185", width=1.7, end_arrow="arr-rose", dashed=True, label="MTI/MSI/MEI", label_pos=(1668, 482))

    c.add_legend_strip(
        [
            ("emerald", "Fetch / BootROM"),
            ("cyan", "★ MosaicRV Innovation"),
            ("blue", "Unified Shared RV64 Backend"),
            ("violet", "VLEN=128 VPU / Hard DSPs"),
            ("amber", "Memory / Cache / XIP$"),
            ("rose", "Security (I08/R16) & RTOS"),
        ],
        "W1.5-Chimera-MCU | Tang Console v4.6 | 101,006 Logic (74%) | 33,477 FF | 260 BSRAM | 24 DSP | 0 Latch | 5/5 0 TNS",
    )
    return c


# =============================================================================
# DIAGRAM 02: 6-Stage Overlapped Pipeline + BPU + Unified Shared Backend
# =============================================================================
def build_diagram_02() -> SvgCanvas:
    c = SvgCanvas(
        1760,
        1120,
        "W1.5-Chimera-MCU v4.6 — 6-Stage Pipeline & High-Issue Shared Backend",
        "4-Ent Sliding Chimera-FE (3-Op/2-µop) • 0c Load-Use Bypass • Thumb-2 HW RAS • Disagg 2×FP32 FMA (3.52x) • Core 2+2K L0/DTCM",
        "W1.5-Chimera-MCU v4.6 6-Stage Overlapped Pipeline, High-Issue Chimera-Nano Frontend, Disaggregated Dual-Lane VPU/FPU, and Core-Internal Hybrid L0/DTCM",
    )
    c.add_kpi_pills([
        ("★ Cyan Border = MosaicRV Innovation", "cyan"),
        ("3-Op/2-µop Chimera-FE", "violet"),
        ("Core 2+2K L0/DTCM (32 BS)", "amber"),
        ("4.288 CM/MHz | 0 TNS", "emerald"),
    ])

    # ---- Stage Column Header Ribbon ----
    stages = [
        (38, 256, "STAGE 1 | IF1", "Addr Gen & SRAM Launch", "emerald"),
        (308, 260, "STAGE 2 | IF2 / FE", "L1 I$ | Align | Chimera FE", "cyan"),
        (658, 252, "STAGE 3 | ID / RF", "Decode & Banked 512×64b RF", "blue"),
        (926, 276, "STAGE 4 | EX / AGU", "2× Canonical ALU + DSP MulDiv", "blue"),
        (1218, 286, "STAGE 5 | MEM / VPU", "1.5-LSU | I08 Guard | VLEN=128", "violet"),
        (1520, 200, "STAGE 6 | WB", "Registered Commit & Retire", "slate"),
    ]
    for sx, sw, stitle, ssub, stheme in stages:
        th = THEMES[stheme]
        c.layers["regions"].append(
            f'  <rect x="{sx}" y="98" width="{sw}" height="40" rx="7" '
            f'fill="{th["sub_fill"]}" stroke="{th["accent"]}" stroke-width="1.2"/>'
        )
        sb = Box(sx, 98, sw, 40, stitle)
        c.text(sx + sw * 0.5, 114, stitle, size=10.2, weight=700, fill=th["title"], anchor="middle", owner=sb, layer="overlay")
        c.text(sx + sw * 0.5, 129, ssub, size=8.6, weight=500, fill=th["muted"], anchor="middle", owner=sb, layer="overlay")

    # Subtle vertical pipeline-register guides
    for gx in (301, 578, 918, 1210, 1512):
        c.layers["bg"].append(
            f'  <line x1="{gx}" y1="146" x2="{gx}" y2="782" stroke="#334155" stroke-width="1.1" stroke-dasharray="4,4"/>'
        )

    # ---- LEFT FRONTEND: UPPER TRACK (Native 0-Cycle Path) ----
    c.region(
        38, 150, 530, 312,
        "Native RV64IMACBF + Zfh + Zicond Path (mode_key == 0)",
        "0-Bubble IF1 BPU • 0-Cycle Bypass • 1.127 IPC / 4.288 CoreMark/MHz",
        theme="emerald",
        badge="0-cyc Bypass",
    )
    c.card(
        52, 198, 232, 108,
        "IF1 PC Mux & Region Decode",
        [
            ("PC Sources: +2/+4, 0-cyc IF1 BPU,", False, "#6ee7b7"),
            ("EX Mispred (2c), Trap mtvec, mret", False, None),
            ("0x8000_* -> Port-A Stage-0 BRAM", True, "#6ee7b7"),
            ("0x2000_*/0x4000_* -> 32 KiB L1 I$", True, "#fde68a"),
        ],
        theme="emerald",
        sub=True,
    )
    c.card(
        52, 318, 232, 130,
        "mcu_bpu (Shared Native+Guest)",
        [
            ("2W 512-BTB (56b) + 64-iBTB (42b)", True, None),
            ("3-Table TAGE-Lite (T0/T1/T2, 16b GHR)", True, None),
            ("8-RAS (Native+Thumb2) | 2-Deep Spec", False, "#6ee7b7"),
            ("0-Bubble Native & Guest Taken Hit!", False, "#6ee7b7"),
            ("64b BPU_PREDS / MISPREDS PMU", True, "#fde68a"),
        ],
        theme="emerald",
        tag="0-Bubble",
    )
    c.card(
        314, 198, 240, 126,
        "mcu_icache_32k + Port-A BRAM",
        [
            ("32 KiB L1 I$ (1024×32B, 17 BSRAMs)", True, "#fde68a"),
            ("1-cyc Hit -> 0-wait Steady Fetch", False, "#6ee7b7"),
            ("1-cyc FENCE.I Valid-Vector Flush", False, None),
            ("4-Beat 32B Burst Refill (XIP/DDR3)", True, None),
        ],
        theme="amber",
        tag="1-cyc Hit",
    )
    c.card(
        314, 336, 240, 112,
        "IF2 16B Aligner & RVC Expander",
        [
            ("Dual 64b Buffer (nib_lo / nib_hi)", True, None),
            ("Cross-8B Boundary Handling", False, None),
            ("16b RVC + 32b RV64 Pre-Align", False, None),
            ("16B Guest IBUF (Non-NPIPE / Cold)", True, "#bae6fd"),
        ],
        theme="emerald",
        sub=True,
    )

    # ---- LEFT FRONTEND: LOWER TRACK (Chimera-Nano Microcoded FE) ----
    c.region(
        38, 476, 530, 298,
        "★ Chimera-Nano Microcoded Frontend (mode_key != 0)",
        "Pure R01 == 0 Translation Frontend • Root Warm ICG Clock-Gated in Native",
        theme="cyan",
        innov=True,
        badge="0 Guest ALUs",
    )
    c.card(
        52, 524, 244, 118,
        "Unmodified mosaic_chimera_nano",
        [
            ("2× 256×64 LUT + TPL 1RW SRAMs", True, "#fde68a"),
            ("PATCH_* Combinational Imm Splicer", True, None),
            ("16×48b Hardware C-Stack (0 µops)", False, "#67e8f9"),
            ("R16 Castagnoli CRC-32C Fail-Closed", False, "#fda4af"),
        ],
        theme="cyan",
        sub=True,
        tag="19.09 kGE",
    )
    c.card(
        52, 654, 244, 106,
        "mcu_bsram_uoc (2W Paired DµC)",
        [
            ("10× SDPX9B (1024 FPGA; 20× 2048 ASIC)", True, None),
            ("1-cyc Hit (98.4–99.0% + PLRU)", False, "#6ee7b7"),
            ("10b/11b Epoch | Cached br/else Targets", True, None),
            ("Non-Draining Cold Fill (-3–4c/Miss)", True, "#fde68a"),
        ],
        theme="cyan",
        sub=True,
        tag="1-cyc Hit",
    )
    c.card(
        314, 524, 240, 236,
        "mcu_chimera_ucode_seq + gbuf_q",
        [
            ("4-Ent Sliding FIFO [Op0, Op1, Op2]", False, "#67e8f9"),
            ("Peak 3 Guest Ops / 2 µops/c (P0+P1)!", False, "#6ee7b7"),
            ("0-cyc Marker Elide (block/loop/end)", False, "#fde68a"),
            ("• 8-Slot Stack-RAT TOS>8 (x16..23)", False, None),
            ("• 2-Wide CALL_SETUP (Full 16B P1!)", False, None),
            ("• call_indirect HW CFI itbl Check", False, "#fda4af"),
            ("• Arbitrary W1g + 2-µop Reg-Shifts", False, None),
            ("• Thumb-2 8-RAS (1c) + 1c Shift-C", False, None),
            ("Out: P0+P1 insn32 + fe_uop_sb_o", True, "#67e8f9"),
        ],
        theme="cyan",
        innov=True,
        align="start",
        tag="3-Op/2-µop",
    )

    # ---- CONVERGENCE MUX (Visual Spotlight!) ----
    # Stylized glowing cyan mux trapezoid cleanly separated from Backend border (x=658)
    c.layers["cards"].append(
        '  <polygon points="582,284 634,324 634,576 582,616" '
        'fill="url(#innov-grad)" stroke="#22d3ee" stroke-width="2.2" filter="url(#glow-cyan)"/>'
    )
    mux_box = Box(582, 324, 52, 252, "mux")
    c.text(608, 424, "★", size=14.0, weight=700, fill="#67e8f9", anchor="middle", owner=mux_box, layer="labels")
    c.text(608, 444, "UNIFIED", size=8.4, weight=700, fill="#e0f2fe", anchor="middle", owner=mux_box, layer="labels")
    c.text(608, 458, "ISSUE", size=8.4, weight=700, fill="#e0f2fe", anchor="middle", owner=mux_box, layer="labels")
    c.text(608, 472, "MUX", size=8.4, weight=700, fill="#67e8f9", anchor="middle", owner=mux_box, layer="labels")
    c.text(608, 496, "mode_key", size=7.2, weight=600, fill="#94a3b8", anchor="middle", mono=True, owner=mux_box, layer="labels")

    # Frontend -> Convergence Mux Wires
    c.wire([(284, 252), (314, 252)], color="#34d399", width=1.6, end_arrow="arr-emerald")
    c.wire([(284, 382), (314, 382)], color="#34d399", width=1.5, end_arrow="arr-emerald", dashed=True)
    c.wire([(434, 324), (434, 336)], color="#fbbf24", width=1.6, end_arrow="arr-amber")
    c.wire([(296, 582), (314, 582)], color="#22d3ee", width=1.6, end_arrow="arr-cyan")
    c.wire([(296, 706), (314, 706)], color="#22d3ee", width=1.6, end_arrow="arr-cyan")
    c.wire([(554, 392), (582, 392)], color="#34d399", width=2.2, end_arrow="arr-emerald")
    c.wire([(554, 540), (582, 540)], color="#22d3ee", width=2.2, end_arrow="arr-cyan")

    # ---- RIGHT ZONE: ONE UNIFIED SHARED RV64IMACBV EXECUTION BACKEND ----
    c.region(
        658, 150, 1062, 624,
        "★ ONE Unified Shared RV64IMACBFV Execution Backend (Zero Duplicate Execution Units)",
        "Both Native RV64IMACBF+Zicond and High-Issue Chimera-Nano Guest µops Stream Down CORE_NPIPE at up to 2 µops/cyc!",
        theme="blue",
        innov=True,
        badge="100% Shared",
    )

    # Stage 3: ID / Banked-RF (x=672..904)
    c.card(
        672, 200, 232, 126,
        "Dual mosaic_decoder + RV64B",
        [
            ("Full Zba/Zbb/Zbs + Zicond in NPIPE!", True, "#6ee7b7"),
            ("RV64A + Zabha + Zacas Overlay", False, None),
            ("RVV 1.0 vsetvli / vill / OP-V", True, "#ddd6fe"),
            ("Up to 2 µops/c (3 Ops/c) Guest!", False, "#67e8f9"),
        ],
        theme="blue",
        tag="2-Wide",
    )
    c.card(
        672, 340, 232, 206,
        "★ Banked u_id_rf + 32×64b FPR",
        [
            ("16× SDPX9B 4R2W (Full 16B P1 Wr!)", True, "#67e8f9"),
            ("12× SDPB 6R3W NaN-Box FPR (28 BS)", True, "#fde68a"),
            ("Bank 0: Host / FreeRTOS (0-cyc IRQ)", False, "#6ee7b7"),
            ("Bank 1: Guest Work & 8-Slot RAT", False, "#e0f2fe"),
            ("  x16..23 TOS0..7 + ostack_mem", True, None),
            ("Banks 2..15: 14 Guest Call Frames", False, "#e0f2fe"),
            ("  Bank 2 [0..15] = Thumb-2 r0..r15", True, None),
            ("4R2W Sync Read + Bypass FFs", False, None),
        ],
        theme="cyan",
        innov=True,
        tag="28 BSRAM",
    )
    c.card(
        672, 560, 232, 198,
        "Hazard & 0-cyc Load-Use Fwd",
        [
            ("Priority Bypass to EX Inputs:", False, "#fde68a"),
            ("1) x0 == 0 Hardwired Zero", True, None),
            ("2) MEM Non-Load ALU + Load-Fin EX!", True, "#6ee7b7"),
            ("3) WB Stage Registered Data", True, None),
            ("4) RF_WB Port / BSRAM Bypass", True, None),
            ("0-cyc Load-Use (incl. Guest NZCV!)", False, "#6ee7b7"),
            ("Drain Handoff: Slow/AMO/VPU/IRQ", False, None),
        ],
        theme="slate",
        sub=True,
        tag="0c Bypass",
    )

    # Stage 4: EX / Shared-ALU (x=932..1196)
    c.card(
        932, 200, 264, 184,
        "★ Dual Canonical mosaic_alu",
        [
            ("Pipe-0 (Shared) + Pipe-1 (Dual-Issue)", False, "#67e8f9"),
            ("Shared 64b Carry-In Adder & Branch CMP", False, None),
            ("6-Stage 127->64 Funnel Shifter", False, None),
            ("RV64B: CLZ/CTZ/CPOP/ROL/ROR/Zicond", True, "#fde68a"),
            ("  1-µop Imm-Shift Carry (Frees P1!)", True, "#6ee7b7"),
            ("ENABLE_FLAG_TAPS=1: 1-cyc 32b", False, "#6ee7b7"),
            ("  NZCV Flags for Thumb-2 (0 dup!)", False, None),
        ],
        theme="cyan",
        innov=True,
        tag="2× ALU",
    )
    c.card(
        932, 398, 264, 114,
        "Branch Resolve & BPU Update",
        [
            ("Carry-Chain 64b Signed/Unsigned CMP", False, None),
            ("Target Calc (BR / JAL / JALR)", True, None),
            ("Authoritative bpu_upd_o -> mcu_bpu", True, "#6ee7b7"),
            ("Mispred Flush: 2-cyc + Arch RAS Restore", False, "#fda4af"),
        ],
        theme="blue",
        sub=True,
    )
    c.card(
        932, 524, 264, 100,
        "Dedicated AGU + Split Detect",
        [
            ("agu_addr = rs1_fwd + imm (64b)", True, None),
            ("Cross-8B Boundary -> 2-Beat Split", False, "#fde68a"),
            ("Byte-Lane Shift & 16b Mask Gen", True, None),
        ],
        theme="blue",
        sub=True,
    )
    c.card(
        932, 636, 264, 122,
        "In-Pipe mcu_muldiv_dsp",
        [
            ("16× MULTALU27X18 Hard DSPs", True, "#fde68a"),
            ("2-cyc In-Pipeline EX MUL (0 Flush!)", False, "#6ee7b7"),
            ("In-Pipeline Iterative DIV/REM", True, None),
            ("Serves RV64M + Wasm + Thumb-2 MUL", False, "#ddd6fe"),
        ],
        theme="violet",
        tag="2c EX MUL",
    )

    # Stage 5: MEM / 1.5-LSU & VPU (x=1224..1498)
    c.card(
        1224, 200, 274, 102,
        "★ Inline I08 66-Bit Bounds Guard",
        [
            ("{2'b0,eff}+{34'b0,stat}+{62'b0,sz}<=lim", True, "#fda4af"),
            ("Blocks OOB & 32b/64b Wrap BEFORE Bus!", False, "#ffe4e6"),
            ("0 Bus Cycles on Trap (mcause=20)", True, "#fde68a"),
        ],
        theme="rose",
        innov=True,
        tag="SBY Proved",
        tag_theme="rose",
    )
    c.card(
        1224, 314, 274, 224,
        "★ u_lsu_1p5 + Core L0/DTCM",
        [
            ("Canonical mosaic_tile_l0 (32 BSRAM):", False, "#67e8f9"),
            ("• 2K L0 (1.25c) + 2K DTCM @ 0x4003_F000", False, "#6ee7b7"),
            ("• 256b Wide L2->512b Fill + 2b Conf", True, None),
            ("0.5-LSU: 4-Entry Coalescing Posted STB", False, "#fde68a"),
            ("• 0-Stall Byte-Exact STB->LD Forward!", False, "#6ee7b7"),
            ("• Async AXI4 AW/W/B Drain (0 RD Block)", False, None),
            ("1.0-LSU: 2-Beat Split + Zabha/Zacas", True, None),
            ("• Unified vmem_elem_active_c (0 stray)", True, "#6ee7b7"),
            ("-> AXI4 Hub -> 32K XIP$ / 64K 0-Inv L2", True, "#fde68a"),
        ],
        theme="cyan",
        innov=True,
        align="start",
        tag="32 BSRAM",
    )
    c.card(
        1224, 550, 274, 208,
        "★ Disagg Dual-Lane VPU/FPU",
        [
            ("2× mcu_fp_lane (2×2 FP + 4 Int = 8 DSP)", False, "#6ee7b7"),
            ("Scalar: 2×FP32 FMA/c (3.52x) + FLW Mix", True, "#fde68a"),
            ("Vector: 64b Lockstep (2×FP32 / 4×FP16)", True, None),
            ("32×64b NaN-Box FPR + 32b Scoreboard", False, "#ddd6fe"),
            ("RV64F+Zfh+Zfbfmin + RVV128 + Wasm f32", False, "#67e8f9"),
            ("ICG_EN=0 FPGA / CKGTX2_9TSVT 55nm", True, "#6ee7b7"),
            ("10/10 Audit PASS | 32.5x FP32 FIR!", False, "#fde68a"),
        ],
        theme="violet",
        innov=True,
        tag="8 DSPs",
    )

    # Stage 6: WB (x=1526..1706)
    c.card(
        1526, 200, 180, 232,
        "Stage 6 | WB",
        [
            ("Pure-FF Registered", False, None),
            ("rf_wb_we_q", True, "#67e8f9"),
            ("rf_wb_addr_q", True, None),
            ("rf_wb_data_q", True, None),
            ("Load Sign/Zero Ext", False, None),
            ("Commits to Active", False, None),
            ("rf_bank[3:0]", True, "#fde68a"),
            ("x0 Masked in Bank 0", False, None),
        ],
        theme="slate",
        tag="1-cyc WB",
    )
    c.card(
        1526, 448, 180, 148,
        "Architectural Retire",
        [
            ("minstret_q += 1", True, None),
            ("chim_guest_cnt += 1", True, "#67e8f9"),
            ("vpu_ops_cnt += 1", True, "#ddd6fe"),
            ("Clear vstart <= 0", True, None),
            ("Precise Trap Fence", False, "#fda4af"),
        ],
        theme="slate",
        sub=True,
    )
    c.card(
        1526, 610, 180, 148,
        "v4.6 FPGA + 55nm",
        [
            ("GW5A: 101.0K LA", True, "#67e8f9"),
            ("33.5K FF | 260 BS", True, "#6ee7b7"),
            ("24 DSP | 0 Latch", True, "#fde68a"),
            ("55nm: 54 Hard SRAM", False, "#ddd6fe"),
            ("2× CKGTX2 (55nm)", False, "#fde68a"),
        ],
        theme="cyan",
        sub=True,
    )

    # Inter-stage Pipeline Wires (zero box or MUX crossings!)
    c.wire([(634, 444), (672, 444)], color="#22d3ee", width=2.4, end_arrow="arr-cyan")
    c.wire([(646, 444), (646, 264), (672, 264)], color="#22d3ee", width=1.8, end_arrow="arr-cyan")
    c.wire([(904, 286), (932, 286)], color="#60a5fa", width=2.0, end_arrow="arr-blue")
    c.wire([(904, 450), (932, 450)], color="#60a5fa", width=1.8, end_arrow="arr-blue")
    c.wire([(904, 660), (932, 660)], color="#60a5fa", width=1.6, end_arrow="arr-blue")
    c.wire([(1196, 260), (1224, 260)], color="#fb7185", width=1.8, end_arrow="arr-rose")
    c.wire([(1196, 426), (1224, 426)], color="#fbbf24", width=2.0, end_arrow="arr-amber")
    c.wire([(1196, 690), (1224, 690)], color="#a78bfa", width=1.8, end_arrow="arr-violet")
    c.wire([(1498, 360), (1526, 360)], color="#cbd5e1", width=2.0, end_arrow="arr")
    c.wire([(1498, 650), (1512, 650), (1512, 510), (1526, 510)], color="#a78bfa", width=1.6, end_arrow="arr-violet")

    # Forwarding & WB Return Bus (clean outer right margin x=1728 -> y=786 -> Banked RF, ZERO card crossings!)
    c.wire(
        [(1706, 316), (1730, 316), (1730, 786), (788, 786), (788, 758)],
        color="#67e8f9",
        width=1.8,
        end_arrow="arr-cyan",
        dashed=True,
        label="WB -> Banked u_id_rf Writeback & 4-Tap Forwarding Bus",
        label_pos=(1274, 786),
    )
    # BPU EX Resolution Return Bus (from Branch Resolve left edge -> gap x=918 -> y=800 -> far-left gutter -> mcu_bpu!)
    c.wire(
        [(932, 492), (918, 492), (918, 800), (28, 800), (28, 382), (52, 382)],
        color="#34d399",
        width=1.5,
        end_arrow="arr-emerald",
        dashed=True,
        label="EX Authoritative BPU Update & Mispred Redirect",
        label_pos=(460, 800),
    )

    # ---- BOTTOM STRIP: 3 Architectural Summary Panels (y=812..1054) ----
    c.region(
        38, 812, 540, 240,
        "Hazard, Stall & Flush Matrix",
        "Exact 6-Stage Overlapped Pipeline Control Semantics",
        theme="slate",
    )
    c.card(
        52, 862, 512, 176,
        "Deterministic Hazard & Ordering Rules (v4.6 High-IPC)",
        [
            ("• ALU->ALU & Load-Use: 0-cyc Stall via 4-Tap + EX Bypass (incl. Guest NZCV!)", False, "#6ee7b7"),
            ("• Core-Internal 2 KiB Tile-L0 Hit: 1.25c Latency + 2 KiB 0-Miss DTCM", False, "#67e8f9"),
            ("• BPU Taken Hit in IF1: 0-Bubble Redirect (2-Deep Guest Spec + 8-RAS)", False, "#6ee7b7"),
            ("• Coalescing Posted STB: 0-Stall Byte-Exact Store-to-Load Forwarding!", False, "#fde68a"),
            ("• In-Pipeline MUL (2-cyc EX) & DIV/REM: 0 Pipeline Flush / 0 STB Drain!", False, None),
            ("• Cross-8B Unaligned / AMO / VPU: Clean Drain to 1.0-LSU / VPU", False, None),
            ("• Traps / IRQs: Flush Younger Stages, Switch Bank 0, Jump mtvec", False, "#fda4af"),
        ],
        theme="slate",
        sub=True,
        align="start",
        body_size=9.0,
    )

    c.region(
        598, 812, 558, 240,
        "CSR, 64-Bit PMU & RTOS Preemption (mcu_csr_pmu_trap)",
        "Hard Real-Time FreeRTOS 1 kHz Preemption Mid-Guest Container",
        theme="rose",
    )
    c.card(
        612, 862, 530, 176,
        "Deterministic Interrupt & Watchdog Architecture",
        [
            ("• Priority Encoder: MEI (11, GPIO) > MSI (3, IPI) > MTI (7, 1 kHz CLINT)", False, "#fecdd3"),
            ("• Atomic Guest Entry: mret with MPIE=1 enables IRQs mid-Wasm/Thumb-2/GBA", False, None),
            ("• 0-Cycle Host Context Protection: IRQ sets rf_bank<=0, saves mode_key", False, "#67e8f9"),
            ("• I16 Hardware Guest Cycle WDT (0x7C6): Traps infinite loops (mcause=26)", False, "#fde68a"),
            ("• 64-Bit PMUs: mcycle, minstret, UOC, CSTACK, OOB, VPU, BPU, 0x7DF..7E1", True, None),
            ("• Honest MISA (0x301) = 0x8000_0000_0000_1127 (RV64IMACBF, F=1, B=1, V=0)", True, "#6ee7b7"),
            ("• Fast 573-cyc taskYIELD | 26.3 µs Avg 1 kHz ISR Jitter Under Wasm Load", False, "#6ee7b7"),
        ],
        theme="rose",
        sub=True,
        align="start",
        body_size=9.0,
    )

    c.region(
        1176, 812, 544, 240,
        "★ Shared-Backend Area & Silicon Advantage",
        "Why Pure Microcode Frontend Beats Standalone Second-CPU Patchwork",
        theme="cyan",
        innov=True,
    )
    c.card(
        1190, 862, 516, 176,
        "Measured Area, Routing & Live Silicon Gains (v4.6)",
        [
            ("• High-Issue FE: Wasm CM +24.4% (1.056), Thumb-2 +19.9% (1.416), GBA +33.8%!", False, "#67e8f9"),
            ("• Disagg Dual-Lane FP (3.52x Dual, 32.5x FIR) + Core 2+2K L0/DTCM (32 BS)", False, "#6ee7b7"),
            ("• Zero-Inv 64K L2 (WBB+PF): T3==T1 (14.22c) >64K rand, 1.27x stream_128k!", False, "#6ee7b7"),
            ("• GW5AST-138 PnR: 101,006 Logic (74%) | 33,477 FF | 260 BSRAM | 24 DSP | 0 Latch", False, None),
            ("• Zero-Dark-Silicon: ICG_EN=0 on FPGA; 2× CKGTX2_9TSVT on 55nm ASIC", True, "#fde68a"),
            ("• Full 16-Bank P1 Unlock (+0 BSRAM) + 8-Slot Stack-RAT (x16..23)", True, None),
            ("• Single Verification Surface: All Guest Ops Share RV64IMACBFV Backend", False, "#e0f2fe"),
        ],
        theme="cyan",
        sub=True,
        align="start",
        body_size=9.0,
    )

    c.add_legend_strip(
        [
            ("emerald", "Native 0-Cycle Path"),
            ("cyan", "★ Chimera-Nano / Banked-RF / Shared-ALU"),
            ("blue", "Shared Scalar Backend"),
            ("violet", "Hard-DSP MulDiv & VPU"),
            ("amber", "1.5-LSU / L1 I$"),
            ("rose", "I08 Guard & RTOS IRQ"),
        ],
        "6-Stage Overlapped Pipeline | Unified RV64IMACBV Execution Backend | R01 == 0",
    )
    return c


# =============================================================================
# DIAGRAM 03: Chimera-Nano R01==0 Microcoded Frontend & Instruction Walk-Throughs
# =============================================================================
def build_diagram_03() -> SvgCanvas:
    c = SvgCanvas(
        1760,
        1140,
        "Chimera-Nano R01 == 0 High-Issue Microcode Frontend & Walk-Throughs (v4.6)",
        "4-Ent Sliding gbuf_q (Peak 3-Op/2-µop) • Full 16-Bank Pipe-1 • 8-Slot Stack-RAT • Thumb-2 HW RAS • Non-Draining Cold Fill",
        "Chimera-Nano v4.6 R01-Clean High-Issue Pipelined Microcoded Frontend, R16 CRC-32C Pack Lifecycle, Banked Register File Mapping, and Instruction Walk-Throughs",
    )
    c.add_kpi_pills([
        ("★ Cyan Border = MosaicRV Innovation", "cyan"),
        ("R01 == 0 (0 Hardcoded Ops)", "emerald"),
        ("R16 CRC-32C Fail-Closed", "rose"),
        ("Banked RF: +0 Extra BSRAMs", "blue"),
    ])

    # ---- BAND 1: R16 Pack Lifecycle Control Ribbon (y=98..244) ----
    c.region(
        36, 98, 1684, 146,
        "1. R16 Transactional Pack Lifecycle & Castagnoli CRC-32C Integrity (mosaic_chimera_nano_mcu_fe)",
        "Zero-Reset Runtime Multi-ISA Hot-Swap (wasm_core_v1 <-> thumb2_nano_v1) • Reflected Poly 0x82F63B78 • Magic \"CHM3\" (0x43484D33)",
        theme="amber",
        badge="Fail-Closed R16",
    )
    p0 = c.card(52, 146, 204, 62, "PACK_EMPTY (3'd0)", [("Reset / Fail-Closed State", False, "#fda4af"), ("Guest Entry -> mcause=22", True, None)], theme="rose", sub=True, align="start")
    p1 = c.card(294, 146, 286, 62, "PACK_STAGED (3'd1)", [("Stream 2× 256×64 LUT+TPL + CHM3", True, "#fde68a"), ("Live CRC-32C (10B/wr) + wr_cnt++", True, None)], theme="amber", sub=True, align="start", tag="BEGIN_LOAD")
    p2 = c.card(618, 146, 276, 62, "PACK_VALIDATED (3'd2)", [("Magic==CHM3 & Caps OK", True, "#6ee7b7"), ("~crc32c==exp & wr_cnt==exp", True, None)], theme="emerald", sub=True, align="start", tag="VALIDATE")
    p3 = c.card(932, 146, 260, 62, "PACK_QUIESCING (3'd4)", [("Drain macro_inflight & FSM", False, None), ("No Cross-Pack Mixing!", False, "#fde68a")], theme="amber", sub=True, align="start", tag="ACTIVATE")
    p4 = c.card(1230, 146, 294, 62, "★ PACK_ACTIVE (3'd3)", [("decode_epoch++ | UOC Flush", True, "#67e8f9"), ("C-Stack=0 | Guest Ready", False, "#e0f2fe")], theme="cyan", innov=True, align="start", tag="ACTIVE")
    p5 = c.card(1544, 146, 160, 62, "cfg_lock_i[1:0]", [("b0: Lock Stage/Wr", True, None), ("b1: Lock Inval (18)", True, "#fda4af")], theme="slate", sub=True, align="start")

    c.wire([(256, 176), (294, 176)], color="#fbbf24", width=1.8, end_arrow="arr-amber")
    c.wire([(580, 176), (618, 176)], color="#34d399", width=1.8, end_arrow="arr-emerald")
    c.wire([(894, 176), (932, 176)], color="#fbbf24", width=1.8, end_arrow="arr-amber")
    c.wire([(1192, 176), (1230, 176)], color="#22d3ee", width=1.8, end_arrow="arr-cyan")
    # Fail-closed return arc
    c.wire(
        [(756, 208), (756, 232), (154, 232), (154, 208)],
        color="#fb7185",
        width=1.5,
        end_arrow="arr-rose",
        dashed=True,
        label="Tamper / Bad Magic / Caps / Truncated -> Fail-Closed PACK_EMPTY (FAULT 13/14/17) | SWITCH_BANK -> FAULT 16",
        label_pos=(460, 230),
    )

    # ---- BAND 2 LEFT: Pure Translation & Microcode Frontend (x=36..870, y=260..712) ----
    c.region(
        36, 260, 834, 452,
        "2. High-Issue Chimera-Nano Frontend (mcu_chimera_fe | ZERO Guest Execution Units)",
        "4-Ent Sliding gbuf_q [Op0,Op1,Op2] -> Peak 3 Guest Ops / 2 µops/cyc into P0+P1 (0 Guest ALUs)",
        theme="cyan",
        innov=True,
        badge="R01 == 0",
    )
    # 0-Cycle Bypass ribbon
    c.card(
        52, 308, 802, 34,
        "mode_key_i == 8'd0  →  Literal 0-Cycle Native RV64IMACBF Bypass  +  Warm mosaic_icg (ICG_EN=0 FPGA / CKGTX2 55nm)",
        [],
        theme="emerald",
        sub=True,
        title_size=9.4,
    )
    # Left input: Guest Bytecode Window
    c.card(
        52, 356, 150, 168,
        "Guest Fetch",
        [
            ("16B IBUF Window", True, "#67e8f9"),
            ("guest_pc_i[63:0]", True, None),
            ("guest_bytes[63:0]", True, None),
            ("Wasm Bytes or", False, None),
            ("Thumb-2 Halfwords", False, None),
            ("(W^X Read-Only)", False, "#fda4af"),
        ],
        theme="slate",
        sub=True,
    )
    # Top middle: BSRAM-UOC Warm Path
    c.card(
        228, 356, 330, 96,
        "★ Fast Warm Path: mcu_bsram_uoc (2W Paired)",
        [
            ("2W Paired DµC (1024/10B FPGA; 2048/20B ASIC)", True, "#67e8f9"),
            ("10b/11b Epoch | Cached br/else Targets (0 Bubble!)", True, "#fde68a"),
            ("Non-Draining Cold Fill (-3-4c) | 2-Deep Spec + RAS", False, "#6ee7b7"),
        ],
        theme="cyan",
        innov=True,
        tag="1-cyc Hit",
    )
    # Bottom middle: Canonical mosaic_chimera_nano_mcu_fe Cold Path
    c.card(
        228, 464, 330, 152,
        "Cold Path: mosaic_chimera_nano_mcu_fe",
        [
            ("lut_sram (256×64b 1RW): [0]v [3:1]cs_op [7:4]len", True, "#fde68a"),
            ("  [9:8]ucnt [17:10]tpl [18]v128 [19]mem [23:20]sz", True, None),
            ("tpl_sram (256×64b 1RW): [31:0]rv_tpl [35:32]pmode", True, "#fde68a"),
            ("  Combinational PATCH_{I12,S12,U20,B13,J21} Splicer", True, None),
            ("16×48b Hardware C-Stack (768 FFs): block/loop/br/end", False, "#67e8f9"),
            ("  Resolves structured CF in 0 backend µops!", False, "#6ee7b7"),
        ],
        theme="amber",
        sub=True,
        align="start",
        body_size=8.6,
        tag="2×256×64",
    )
    # Security Guard card below
    c.card(
        52, 626, 506, 70,
        "★ Inline I08 66-Bit Wrap-Safe Linear-Memory Bounds Guard (4/4 SBY Proved)",
        [
            ("end66 = {2'b0, eff_off} + {34'b0, static_off} + {62'b0, sz} <= {2'b0, limit}", True, "#fda4af"),
            ("0-cyc check gates EVERY guest load/store before u_lsu_1p5 commit -> mcause=20 on OOB / Wrap!", False, "#ffe4e6"),
        ],
        theme="rose",
        innov=True,
        body_size=8.6,
    )
    # Right inside FE: mcu_chimera_ucode_seq
    c.card(
        584, 356, 270, 340,
        "★ mcu_chimera_ucode_seq + gbuf_q",
        [
            ("4-Ent Sliding FIFO [Op0, Op1, Op2]", False, "#67e8f9"),
            ("Peak 3 Guest Ops / 2 µops/cyc (P0+P1)!", False, "#6ee7b7"),
            ("0-cyc Marker Elide (block/loop/end/drop)", False, "#fde68a"),
            ("1. W1/F1/F2 + Op2 on P1 (0 Discard!)", False, None),
            ("2. 8-Slot Stack-RAT TOS>8 -> ostack_mem", False, None),
            ("3. 2-Wide CALL_SETUP -> Full 16-Bank P1", False, None),
            ("4. call_indirect -> HW CFI itbl Check", False, "#fda4af"),
            ("5. Arbitrary W1g Const + 2-µop Reg-Shifts", False, None),
            ("6. Thumb-2 8-RAS (1c ret) + 1c Shift-C", False, None),
            ("7. 0xFD v128 -> RVV + f32 -> Dual-Lane FP", False, "#ddd6fe"),
            ("--------------------------------------", True, "#475569"),
            ("Dual-Issue Stream to Unified Backend:", False, "#67e8f9"),
            ("P0 + P1 fe_uop_insn32_o (Native RV64)", True, "#e0f2fe"),
            ("fe_uop_sb_o: {is_linmem, wr_nzcv, v128,", True, "#bae6fd"),
            ("              rf_bank[3:0], commit}", True, "#bae6fd"),
        ],
        theme="cyan",
        innov=True,
        align="start",
        body_size=8.6,
        tag="3-Op/2-µop",
    )

    # FE Internal Wires
    c.wire([(202, 404), (228, 404)], color="#22d3ee", width=1.8, end_arrow="arr-cyan")
    c.wire([(202, 490), (228, 490)], color="#fbbf24", width=1.8, end_arrow="arr-amber")
    c.wire([(558, 404), (584, 404)], color="#22d3ee", width=1.8, end_arrow="arr-cyan")
    c.wire([(558, 536), (584, 536)], color="#fbbf24", width=1.8, end_arrow="arr-amber")
    c.wire([(393, 464), (393, 452)], color="#22d3ee", width=1.3, end_arrow="arr-cyan", dashed=True)

    # ---- BAND 2 RIGHT: Zero-Cost Banked RF & Unified Backend Targets (x=898..1720, y=260..712) ----
    c.region(
        898, 260, 822, 452,
        "3. Zero-Cost Banked u_id_rf (512 × 64b) & Unified RV64IMACBV Backend Convergence",
        "Eliminates Separate Guest RF (-4 BSRAMs) & Eliminates All Duplicated Guest ALUs/Shifters/Bitmanip/Flag-ALUs",
        theme="blue",
        badge="+0 RF BSRAMs",
    )
    # Banked RF Sub-Box
    c.region(
        914, 306, 790, 212,
        "★ Banked u_id_rf — 16× SDPX9B 4R2W BSRAMs Indexed by {rf_bank_i[3:0], reg_idx[4:0]}",
        "93.75% of 512-row SDPX9B sat unused; 16 Banks unlock Host + Stack-RAT + 14 Call Frames at +0 BSRAMs!",
        theme="cyan",
        innov=True,
    )
    c.card(
        928, 354, 218, 150,
        "Bank 0: Host / FreeRTOS",
        [
            ("guest_active == 0", True, "#6ee7b7"),
            ("x0: Hardwired Zero", True, None),
            ("x1..x31: M-Mode ABI", True, None),
            ("100% Unreachable by Guest", False, "#fda4af"),
            ("0-cyc IRQ Switch to Bank 0!", False, "#6ee7b7"),
        ],
        theme="emerald",
        sub=True,
        align="start",
        body_size=8.7,
    )
    c.card(
        1158, 354, 272, 150,
        "Bank 1: Guest Work & 8-Slot RAT",
        [
            ("x0=0 | x1..x8: Wasm Globals", True, "#67e8f9"),
            ("x16..x23: 8-Slot Stack-RAT TOS0..7", True, "#fde68a"),
            ("TOS>8 -> 256×64b ostack_mem BSRAM", False, None),
            ("x28: T0/osp | x29: T1/linmem_base", True, None),
            ("x30..x31: ucode_seq Scratch", True, None),
        ],
        theme="cyan",
        sub=True,
        align="start",
        body_size=8.7,
    )
    c.card(
        1442, 354, 248, 150,
        "Banks 2..15: Frames & Thumb-2",
        [
            ("Full 16-Bank P1 Write (All 512!)", False, "#fde68a"),
            ("Wasm: 14 Call Frames (2W Setup!)", True, None),
            ("Thumb-2 Bank 2 [0..15] = r0..r15", True, "#e0f2fe"),
            ("  [13]=SP  [14]=LR (8-RAS)  [15]=PC", True, None),
            ("NZCV <- Shared mosaic_alu Taps!", False, "#6ee7b7"),
        ],
        theme="violet",
        sub=True,
        align="start",
        body_size=8.7,
    )

    # 4 Shared Execution Backend Targets
    c.card(
        914, 534, 200, 162,
        "★ Shared mosaic_alu",
        [
            ("2× Canonical ALU", False, "#67e8f9"),
            ("RV64I + Zba/Zbb/Zbs", True, "#fde68a"),
            ("1-µop Imm-Shift Carry", True, "#6ee7b7"),
            ("ENABLE_FLAG_TAPS=1", True, "#6ee7b7"),
            ("1-cyc 32b NZCV Flags", False, None),
        ],
        theme="cyan",
        innov=True,
        body_size=8.8,
    )
    c.card(
        1126, 534, 174, 162,
        "Shared MulDiv",
        [
            ("mcu_muldiv_dsp", True, None),
            ("16× MULTALU27X18", True, "#fde68a"),
            ("2-cyc 64×64 MUL", False, None),
            ("Canonical DIV/REM", False, None),
            ("Native + Guest MUL", False, "#ddd6fe"),
        ],
        theme="blue",
        body_size=8.8,
    )
    c.card(
        1312, 534, 194, 162,
        "Shared 1.5-LSU + L0",
        [
            ("Core 2+2K L0/DTCM", True, "#67e8f9"),
            ("32 BS | 1.25c / 0m", False, "#6ee7b7"),
            ("0-Stall STB->LD Fwd", False, "#fde68a"),
            ("Inline I08 66b Gate", True, "#fda4af"),
            ("-> AXI4 -> 64K 0-Inv L2", True, None),
        ],
        theme="amber",
        body_size=8.8,
    )
    c.card(
        1518, 534, 186, 162,
        "Disagg VPU / FPU",
        [
            ("2× Lane + SRT-4 Div", True, None),
            ("8× DSPs (4 Int+2×2 FP)", True, "#fde68a"),
            ("4× VRF + 12× FPR", True, None),
            ("RV64F/Zfh + RVV + f32", False, "#ddd6fe"),
            ("2×FP32 FMA | 32.5x FIR", False, "#6ee7b7"),
        ],
        theme="violet",
        body_size=8.8,
    )

    # Frontend -> Backend Convergence Arrow
    c.wire([(854, 434), (914, 434)], color="#22d3ee", width=2.4, end_arrow="arr-cyan", label="2W µop", label_pos=(884, 412))
    c.wire([(1014, 518), (1014, 534)], color="#60a5fa", width=1.6, end_arrow="arr-blue")
    c.wire([(1213, 518), (1213, 534)], color="#60a5fa", width=1.6, end_arrow="arr-blue")
    c.wire([(1409, 518), (1409, 534)], color="#fbbf24", width=1.6, end_arrow="arr-amber")
    c.wire([(1611, 518), (1611, 534)], color="#a78bfa", width=1.6, end_arrow="arr-violet")

    # ---- BAND 3: Concrete End-to-End Instruction Translation Walk-Throughs (y=728..1072) ----
    c.region(
        36, 728, 844, 344,
        "4A. Concrete W3C WebAssembly Translation Walk-Throughs (wasm_core_v1 Pack)",
        "Guest Bytecode  →  High-Issue Chimera-Nano Microcode (Peak 3-Op/2-µop)  →  Unified Shared Backend",
        theme="cyan",
    )
    wasm_rows = [
        ("i32.add (0x6A)", "ADDW x17, x17, x16 (1 µop, Bank 1 TOS0/1)", "Shared mosaic_alu (Bank 1)", "blue"),
        ("i32.clz (0x67)", "CLZW x16, x16      (1 µop, RV64B Zbb LZC)", "Shared mosaic_alu LZC Tree", "cyan"),
        ("i32.load off", "LWU x16, off(x16)  [1 µop! Inline I08=1]", "I08 66b -> Shared 1.5-LSU -> L0", "amber"),
        ("v128/f32 (0xFD/92)", "VADD.VV / FADD.S -> Disagg Dual-Lane FP", "Shared 8-DSP Disagg VPU/FPU", "violet"),
        ("call / return", "2-Wide CALL_SETUP (P0+P1) -> Banks 2..15", "Full 16-Bank u_id_rf (0 spill)", "emerald"),
    ]
    ry = 778
    for gop, uop, target, rth in wasm_rows:
        th = THEMES[rth]
        c.card(52, ry, 148, 48, gop, [], theme="slate", sub=True, title_size=9.8)
        c.card(224, ry, 366, 48, uop, [], theme="cyan", sub=True, title_size=8.9)
        c.card(614, ry, 250, 48, target, [], theme=rth, sub=True, title_size=9.1)
        c.wire([(200, ry + 24), (224, ry + 24)], color="#22d3ee", width=1.5, end_arrow="arr-cyan")
        c.wire([(590, ry + 24), (614, ry + 24)], color=th["accent"], width=1.5, end_arrow=f"arr-{rth}")
        ry += 56

    c.region(
        898, 728, 822, 344,
        "4B. ARMv7-M Thumb-2 Walk-Throughs (thumb2_nano_v1) & Security Isolation Matrix",
        "Zero-Reset Hot-Swap on Exact Same Silicon • Zero Hardcoded ARM Opcodes in RTL",
        theme="violet",
    )
    t2_rows = [
        ("ADDS r0,r1,r2", "ADDW b2[0],b2[1],b2[2] [wr_nzcv=7, 1c!]", "Shared mosaic_alu FlagTaps", "cyan"),
        ("LDR r0,[r1,#i]", "LWU b2[0], i(b2[1]) [1 µop! Inline I08]", "I08 66b -> Shared 1.5-LSU", "amber"),
        ("BL / BX lr", "8-RAS Push/Pop -> 1c Spec Ret (+P1 Shift!)", "Shared u_bpu 8-RAS (1c ret)", "blue"),
    ]
    ry = 778
    for gop, uop, target, rth in t2_rows:
        th = THEMES[rth]
        c.card(914, ry, 146, 50, gop, [], theme="slate", sub=True, title_size=9.6)
        c.card(1084, ry, 346, 50, uop, [], theme="violet", sub=True, title_size=8.9)
        c.card(1454, ry, 250, 50, target, [], theme=rth, sub=True, title_size=9.1)
        c.wire([(1060, ry + 25), (1084, ry + 25)], color="#a78bfa", width=1.5, end_arrow="arr-violet")
        c.wire([(1430, ry + 25), (1454, ry + 25)], color=th["accent"], width=1.5, end_arrow=f"arr-{rth}")
        ry += 58

    # Security Matrix Summary Card below Thumb-2 walk-throughs
    c.card(
        914, 958, 790, 98,
        "★ Formal Security & Real-Time Containerization Matrix (No MMU Required!)",
        [
            ("R01 == 0: 0 hardcoded guest opcodes  |  R16 CRC-32C: tamper/truncation -> PACK_EMPTY  |  W^X: Code outside LinMem", True, "#fde68a"),
            ("I08 66b Guard: 0-byte leak on OOB/32b/64b wrap (CANARY_CORRUPT=0)  |  HW CFI itbl (mcause=23)  |  I16 WDT (mcause=26)", True, "#fda4af"),
            ("Tile-L0 Domain Isolation: 0 cross-domain stale hits + 1-cyc Flash-Inv + Zero-Scrub  |  FreeRTOS: 0-cyc Bank-0 IRQ Preempt", False, "#6ee7b7"),
        ],
        theme="rose",
        innov=True,
        body_size=8.6,
    )

    c.add_legend_strip(
        [
            ("amber", "R16 Pack & LUT/TPL"),
            ("cyan", "★ Microcode FE & Banked RF"),
            ("blue", "Shared Scalar ALU/MulDiv"),
            ("violet", "Thumb-2 & Shared VPU"),
            ("emerald", "0-Cycle Native / Bank 0"),
            ("rose", "I08 / R16 / CFI / WDT"),
        ],
        "Canonical MosaicRV Thesis: Pure R01==0 Microcode Frontend + One Unified RV64IMACBV Backend",
    )
    return c


# =============================================================================
# DIAGRAM 04: Split I-Side (BootROM + HW XIP + L1 I$) & D-Side (L0 + L2 + DDR3)
# =============================================================================
def build_diagram_04() -> SvgCanvas:
    c = SvgCanvas(
        1760,
        1140,
        "W1.5-Chimera-MCU v4.6 — Split I-Side (I$/XIP$) & D-Side (L0/0-Inv L2/DDR3)",
        "Split-Channel 3×4 AXI4 Hub • 32 KiB 2-Way XIP$ + Prefetch • Core-Internal 2+2K L0/DTCM • 64 KiB 2048×32B Zero-Inv WB L2 (WBB+PF)",
        "W1.5-Chimera-MCU v4.6 Split Instruction-Side BootROM, 32 KiB 2-Way XIP Cache + Prefetcher, 32 KiB L1 I-Cache, Core-Internal 2+2 KiB Tile-L0/DTCM, 64 KiB Zero-Inversion WB L2, and 1 GiB DDR3 Datapath",
    )
    c.add_kpi_pills([
        ("★ Cyan Border = MosaicRV Innovation", "cyan"),
        ("L1 I$ + 32K XIP$: 80 MB/s", "emerald"),
        ("Core-Internal L0/DTCM: 32 BS", "cyan"),
        ("64K 0-Inv L2 (WBB+PF) + 1G DDR3", "amber"),
    ])

    # ---- TOP LEFT: I-SIDE + UNIFIED 32 KiB XIP CACHE & PREFETCHER (x=36..864, y=98..700) ----
    c.region(
        36, 98, 828, 602,
        "I-Side + Unified 32 KiB 2-Way XIP$ + Next-Line Stream Prefetcher",
        "Eliminates Both Cold I$ Refill Stalls AND D-Side .rodata / Jump-Table SPI Flash Stalls (98.8% XIP$ Hit!)",
        theme="emerald",
        badge="44 BSRAMs (8+17+19)",
    )
    c.card(
        180, 148, 540, 66,
        "mcu_if_stage (IF1/IF2) + IF1 mcu_bpu (2W 512-BTB 56b | TAGE | 64-iBTB | 8-RAS)",
        [
            ("0x8000_0000..3FFF -> Port-A BRAM  |  0x2000_* XIP & 0x4000_* DDR3 -> L1 I$", True, "#a7f3d0"),
        ],
        theme="emerald",
        align="start",
        tag="0-Bubble",
    )
    # Left branch: Stage-0 BootROM
    c.card(
        52, 250, 296, 152,
        "tang_bram_bootrom (Stage-0)",
        [
            ("16 KiB (8 DPB): 1,808B Stage-0 + RAM", True, "#fde68a"),
            ("0x8000_0000..3FFF (.data/.bss/STG0)", True, "#6ee7b7"),
            ("Port-A: Dedicated 0-wait 1-cyc IF", False, None),
            ("Port-B: 64b AXI4 SLV2 (.data/.bss)", False, None),
            ("Shrunk 256 KiB -> 16 KiB (-120 BSRAMs)", False, "#a7f3d0"),
        ],
        theme="emerald",
        sub=True,
        tag="1-cyc Hit",
    )
    # Right branch: 32 KiB L1 I-Cache
    c.card(
        374, 250, 474, 152,
        "★ mcu_icache_32k (32 KiB Direct-Mapped L1 I$)",
        [
            ("1024 lines × 32B (4096×64b) | 17 BSRAMs Total", True, "#67e8f9"),
            ("Data: 4×(4096×16b) SDPB [16] | Tag: 1024×17b [1]", True, "#fde68a"),
            ("1024-bit FF Valid Vector -> True 1-cyc FENCE.I Flush!", False, "#6ee7b7"),
            ("1-cyc Hit (80 MB/s) | MMIO PMU 0x1005_0078/0080", False, None),
            ("Holds Native C + FreeRTOS + wasm3 Loop (99.7% Hit)", False, "#e0f2fe"),
        ],
        theme="cyan",
        innov=True,
        tag="1-cyc Hit",
        tag_theme="emerald",
    )
    # Below L1 I$: 32 KiB 2-Way Hardware XIP Cache + Next-Line Stream Prefetcher & W25Q64
    c.card(
        52, 438, 444, 134,
        "★ tang_xip_cache_prefetch (32K 2-Way + Prefetch)",
        [
            ("512 Sets × 2 Ways × 32B | 19 BSRAMs (1-cyc Hit!)", True, "#67e8f9"),
            ("Serves BOTH I$ 4-Beat Bursts & D-Side .rodata Loads!", False, "#6ee7b7"),
            ("Autonomous L+1 (+32B) CS#-Held Background Prefetch", False, "#fde68a"),
            ("{gen8, pref, tag9} BSRAM Tags (0 Soft-FF Bloat!)", True, None),
            ("Clean Abort on New Miss or MMIO 0x1004_0000", False, "#fda4af"),
        ],
        theme="cyan",
        innov=True,
        tag="19 BSRAM",
    )
    c.card(
        526, 438, 322, 134,
        "tang_spi_flash + W25Q64 (8 MiB)",
        [
            ("Mode-0 0x03 @ 5.00 MHz Continuous CS#", True, "#fde68a"),
            ("0x00_0000..57_FFFF: .fs (5.04 MiB)", True, None),
            ("0x58_0000: CHM5 Wasm 1.5K (0x2058_0000)", True, "#a7f3d0"),
            ("0x60_0000: MRV4 FW 270K (0x2060_0000)", True, "#67e8f9"),
            ("  -> Verified Entry Point: 0x2060_0040!", True, "#6ee7b7"),
        ],
        theme="amber",
        sub=True,
        tag="8 MiB",
    )
    # Stage-0 MRV4 Boot Sequence Ribbon
    c.region(
        52, 588, 796, 98,
        "Autonomous Stage-0 Boot Flow (MRV4 Header 0x4D525634 + Castagnoli CRC-32C + Unbrickable UART Rescue)",
        "",
        theme="slate",
    )
    boot_steps = [
        (64, 132, "1. POR 0x8000_0000", "Init Stack & UART", "emerald"),
        (214, 134, "2. Probe W25Q64", "JEDEC=0xEF4017", "amber"),
        (366, 166, "3. XIP MRV4+CRC32C", "Fail -> UART Rescue!", "rose"),
        (550, 140, "4. Copy .data/.bss", "-> BRAM + STG0", "blue"),
        (708, 128, "5. Jump XIP Entry", "0x2060_0040 (NPIPE)", "cyan"),
    ]
    for idx_b, (bx, bw, bt, bs, bth) in enumerate(boot_steps):
        c.card(bx, 620, bw, 54, bt, [(bs, True, None)], theme=bth, sub=True, title_size=8.8, body_size=7.9)
        if idx_b > 0:
            prev_x = boot_steps[idx_b - 1][0] + boot_steps[idx_b - 1][1]
            c.wire([(prev_x, 647), (bx, 647)], color="#cbd5e1", width=1.4, end_arrow="arr")

    # I-Side Wires
    c.wire([(320, 214), (320, 232), (200, 232), (200, 250)], color="#34d399", width=1.8, start_arrow="arr-emerald", end_arrow="arr-emerald", label="Port-A 64b", label_pos=(256, 232))
    c.wire([(570, 214), (570, 250)], color="#22d3ee", width=1.8, start_arrow="arr-cyan", end_arrow="arr-cyan", label="64b 1-cyc", label_pos=(632, 232))
    c.wire([(610, 402), (610, 420), (274, 420), (274, 438)], color="#22d3ee", width=1.8, start_arrow="arr-cyan", end_arrow="arr-cyan", label="AXI4 I$ 4-Beat + D-Side .rodata -> XIP$", label_pos=(442, 420))
    c.wire([(496, 505), (526, 505)], color="#fbbf24", width=1.8, start_arrow="arr-amber", end_arrow="arr-amber")

    # ---- TOP RIGHT: D-SIDE 3-TIER DATA HIERARCHY (x=892..1720, y=98..700) ----
    c.region(
        892, 98, 828, 602,
        "D-Side Path — Core-Internal 2+2K L0/DTCM + 3×4 AXI4 Hub + 64K 0-Inv L2 + DDR3",
        "Core-Internal L0 (1.25c) & 0-Miss DTCM -> Zero-Inversion 2048×32B L2 (WBB+PF) -> 1 GiB DDR3",
        theme="amber",
        badge="82 BSRAM (32+34+16)",
    )
    # Tier 0: 1.5-LSU + DMA Master
    c.card(
        908, 148, 540, 88,
        "Tier 0: mcu_lsu_1p5 + Coalescing STB + Inline I08 Guard",
        [
            ("0.5-LSU: 4-Entry Coalescing STB + 0-Stall Byte-Exact Store->Load Forwarding!", True, "#6ee7b7"),
            ("Async AXI4 AW/W/B Drain Never Blocks L0 Read Hits or AXI4 AR/R Reads!", False, "#fde68a"),
        ],
        theme="blue",
        tag="0-Stall Fwd",
    )
    c.card(
        1468, 148, 236, 88,
        "ST7735S LCD DMA (M2)",
        [
            ("Priority AXI4 Master (QoS=12)", False, "#ddd6fe"),
            ("Direct via Hub -> L2 (Bypasses L0!)", True, "#fde68a"),
        ],
        theme="violet",
        tag="AXI4 M2",
    )
    # Tier 1: Hybrid Canonical 2+2 KiB Tile-L0 / Hard-RT DTCM (STRICTLY Core-Internal under mcu_lsu_1p5!)
    c.card(
        908, 272, 540, 114,
        "★ Tier 1: Core-Internal mosaic_tile_l0 (2+2K L0/DTCM)",
        [
            ("Inside u_lsu_1p5: 16S×4W (2W DTCM) | 2B | 64B | 32 BSRAM", True, "#67e8f9"),
            ("1.25c L0 Hit + 0-Miss DTCM @ 0x4003_F000 (256/256 Hits!)", False, "#6ee7b7"),
            ("WT + Upd-on-Hit | Domain Iso | 1c Flash-Inv + Zero-Scrub", False, "#fda4af"),
        ],
        theme="cyan",
        innov=True,
        tag="32 BSRAM",
        tag_theme="emerald",
    )
    # Tier 2: 64 KiB Zero-Inversion WB L2 (WBB + Prefetch!)
    c.card(
        908, 422, 796, 114,
        "★ Tier 2: tang_l2_cache_64k — 64 KiB Zero-Inversion WB L2 (WBB + Stride Prefetch)",
        [
            ("2048 lines × 32B | 34 BSRAMs | Direct ST_TAG_CHK Miss Launch (0-cyc hop -> T3 == T1 on >64K rand!)", True, "#fde68a"),
            ("1-Entry Non-Blocking Victim WBB (~282 FFs, Demand Read First!) + Single-Beat Read/Write Bypass (-1c)", False, "#6ee7b7"),
            ("Confidence-Filtered Stride Prefetch (stream_128k 1.27x vs T1!) | 256b Wide Fill to Core L0 | 64b PMUs", False, "#67e8f9"),
        ],
        theme="amber",
        innov=True,
        tag="0-Inv + WBB",
    )
    # Tier 3: DDR3 EMIF CDC + Physical DDR3
    c.card(
        908, 572, 412, 114,
        "Tier 3A: tang_ddr3_subsys (EMIF v5.9 + CDC)",
        [
            ("256-bit (32B) Native BL8 (1 Burst / 32B Line!)", True, "#fde68a"),
            ("Glitch-Free 2-FF Req/Ack Toggle CDC Bridge:", False, None),
            ("clk_sys_pll 10.000 MHz <-> ddr_ui_clk 78.125 MHz", True, "#67e8f9"),
            ("ddr_mem_clk 312.5 MHz | 16 EMIF BSRAMs", False, None),
        ],
        theme="amber",
        sub=True,
        tag="256b CDC",
    )
    c.card(
        1348, 572, 356, 114,
        "Tier 3B: 1 GiB Physical DDR3 SDRAM",
        [
            ("2× SK hynix H5TQ4G63EFR-RDC (0x4000_0000+)", True, "#fde68a"),
            ("32-bit DQ (SSTL15) | 4× DQS (SSTL15D)", True, None),
            ("15-bit Row A[14:0] | 8 Banks BA[2:0]", True, None),
            ("Verified: 1 MiB Walk + 6-Region 1 GiB Span", False, "#6ee7b7"),
        ],
        theme="slate",
        tag="1 GiB",
        tag_theme="amber",
    )

    # D-Side Wires (M2 DMA flows DIRECTLY to u_axi_hub -> L2, NEVER touching Core-Internal L0!)
    c.wire([(1178, 236), (1178, 272)], color="#22d3ee", width=2.0, start_arrow="arr-cyan", end_arrow="arr-cyan", label="Core-Internal 1c", label_pos=(1096, 254))
    c.wire([(1178, 386), (1178, 422)], color="#22d3ee", width=2.0, start_arrow="arr-cyan", end_arrow="arr-cyan", label="3×4 AXI4 Hub + 256b Fill", label_pos=(1312, 404))
    c.wire([(1586, 236), (1586, 422)], color="#a78bfa", width=2.0, start_arrow="arr-violet", end_arrow="arr-violet", label="M2 -> Hub -> L2 (No L0)", label_pos=(1586, 329))
    c.wire([(1114, 536), (1114, 572)], color="#fbbf24", width=2.4, start_arrow="arr-amber", end_arrow="arr-amber", label="256b 0-Inv Burst", label_pos=(1210, 554))
    c.wire([(1320, 629), (1348, 629)], color="#cbd5e1", width=2.2, start_arrow="arr", end_arrow="arr", label="32b", label_pos=(1334, 606))

    # ---- BOTTOM 3 PANELS (y=718..1072) ----
    # Panel A: 64-Bit Physical Address Map
    c.region(
        36, 718, 550, 354,
        "A. Complete 64-Bit Physical Address Map",
        "Zero-Overlap SoC, Core-Internal DTCM & 1 GiB DDR3 Partitioning",
        theme="slate",
    )
    c.card(
        50, 766, 522, 292,
        "Physical Address Ranges (adr[63:32] == 0)",
        [
            ("0x8000_0000..3FFF   16 KiB  Stage-0 (1.8K) + .data/.bss/Stack + STG0", True, "#6ee7b7"),
            ("0x4000_0000..7FFF   1 GiB   Physical DDR3 SDRAM (Core L0 + 0-Inv L2):", True, "#fde68a"),
            ("  4000_0000..1FFFF  128K    ST7735S RGB565 FB0 & FB1 (40K ea)", True, None),
            ("  4002_0000..3DFFF  120K    CoreMark/Dhry & Large Static Buffers", True, None),
            ("  4003_F000..F7FF   2 KiB   Core-Internal Hard-RT DTCM (L0_CTRL[2]!)", True, "#6ee7b7"),
            ("  4003_FF00 / 50000 256B×2  Pre- & Post-Arena Security Canaries", True, "#fda4af"),
            ("  4004_0000..4FFFF  64K     I08-Guarded Guest Arena (Wasm/Thumb-2)", True, "#67e8f9"),
            ("  4006_0000..BFFFF  384K    Multi-Func Wasm Code + Upload + CF Tbl", True, None),
            ("  400C_0000..FFFFF  256K    4-Page GBA Emulator Arena (gba_emu)", True, "#ddd6fe"),
            ("  4010_0000..1FFFFF 1 MiB   Cache-Stress Sweep & Walk Memtest", True, None),
            ("  4020_0000..3FFFFF 2 MiB   FreeRTOS heap_4 (1.5M) + wasm3 (512K)", True, None),
            ("0x2060_0000 / 2058  XIP     MRV4 FW (270K) + CHM5 Wasm (1.5K)", True, "#67e8f9"),
            ("0x1000_0000..1005_* MMIO    UART/USB | LCD | GPIO | SPI | L0/L2/Hub", True, None),
            ("0x0200_0000..FFFF   64 KiB  CLINT (msip, mtimecmp, mtime @ 10.00 MHz)", True, "#fecdd3"),
        ],
        theme="slate",
        sub=True,
        align="start",
        valign="top",
        body_size=8.0,
    )

    # Panel B: 4-Combo Ablation & Latency Ladder
    c.region(
        604, 718, 552, 354,
        "B. 4-Combo (L0, L2) Ablation & Zero-Inversion Ladder (v4.6)",
        "Live Silicon Proves 0.00c >64K Inversion (T3==T1) & 1.27x Stream Win!",
        theme="cyan",
        innov=True,
    )
    c.card(
        618, 766, 524, 134,
        "Monotonic 4-Combo Modes — ZERO >64 KiB Inversion!",
        [
            ("T0_RAW    (L0=0, L2=0): Direct Physical DDR3 (13.35–14.22 cyc/op)", True, "#fda4af"),
            ("T1_L0ONLY (L0=1, L2=0): 2 KiB Core-L0 (1.25c <=2K, 14.22c >2K)", True, "#67e8f9"),
            ("T2_L2ONLY (L0=0, L2=1): 64 KiB 0-Inv L2 (12.12c <=64K, 14.22c)", True, "#fde68a"),
            ("T3_FULL   (L0=1, L2=1): 1.25c -> 12.12c -> 14.22c (0.00c inv!)", True, "#6ee7b7"),
            ("  * stream_128k (>64K): T3 12.14c vs T1 15.36c (1.27x Faster!)", False, "#bae6fd"),
        ],
        theme="cyan",
        sub=True,
        align="start",
        body_size=8.6,
    )
    c.card(
        618, 912, 524, 146,
        "End-to-End Latency & Bandwidth Summary (@ 10.000 MHz)",
        [
            ("Stage-0 BRAM + 32K L1 I$:  1 cyc  (80 MB/s)   |  25 BSRAMs (8+17)", True, "#6ee7b7"),
            ("32 KiB 2-Way XIP$ + Pref:  1 cyc  (80 MB/s)   |  19 BSRAMs (I+D!)", True, "#67e8f9"),
            ("Hybrid 2+2K L0 / DTCM   :  1.25c  L0 / 0m DTCM|  32 BSRAMs (Core)", True, "#6ee7b7"),
            ("Coalescing Posted STB   :  0 cyc  LD-Fwd/Post |   0 BSRAM (4 FFs)", True, "#e0f2fe"),
            ("64K 0-Inv WB L2 (Lat=5) : 12.12c  + WBB + PF  |  34 BSRAMs (32B!)", True, "#fde68a"),
            ("W25Q64 Seq Prefetch SPI : ~137c/8B (~0.52MB/s) |  0 BSRAM (5.00M)", True, "#cbd5e1"),
        ],
        theme="slate",
        sub=True,
        align="start",
        body_size=8.6,
    )

    # Panel C: FPGA-to-ASIC W1-Chimera-MCU SRAM Mapping
    c.region(
        1174, 718, 546, 354,
        "C. FPGA-to-ASIC W1-Chimera-MCU SRAM / TCM Mapping",
        "100% Reset-Free 1RW $mem_v2 -> Direct 55nm & 130nm Hard Macro Binding",
        theme="amber",
    )
    c.card(
        1188, 766, 518, 292,
        "GW5AST-138B FPGA  →  W1-Chimera-MCU ASIC Macros",
        [
            ("1. Chimera-Nano LUT + TPL (2× 256×64, 4 KiB):", False, "#67e8f9"),
            ("   55nm: 2× ics55_ecos_sram_256x64_m4_ww (0.0350 mm²)", True, None),
            ("   130nm: 2× RM_IHPSG13_1P_256x64_c2_bm_bist (0.1864 mm²)", True, None),
            ("2. Local D-TCM / BootROM (w1_chimera_mcu_top):", False, "#6ee7b7"),
            ("   55nm: ics55_ecos_sram_512x64_m4 (4 KiB, 0.0270 mm²)", True, None),
            ("   130nm: RM_IHPSG13_1P_512x64_c2_bm_bist (0.1501 mm²)", True, None),
            ("3. Banked u_id_rf (512×64b), u_fpr_rf (32×64b), VRF:", False, "#ddd6fe"),
            ("   FPGA: 16+12+4 BSRAM -> 55nm: 54 Hard Macros (0 Blackbox)", True, None),
            ("4. Canonical mosaic_tile_l0 (4 KiB + Hybrid Hard-DTCM):", False, "#fde68a"),
            ("   55nm: 0.0541 mm² (2× 1RW)  |  130nm: 0.3002 mm²", True, None),
            ("   ENABLE_DTCM_MODE=1 fuses deterministic DTCM + Clean L0!", False, "#67e8f9"),
            ("5. External Flash XIP Upgrade Path on ASIC:", False, "#cbd5e1"),
            ("   Mode-0 1-bit SPI (0x03) -> Quad-SPI (0xEB, 4× BW) XIP", True, None),
        ],
        theme="amber",
        sub=True,
        align="start",
        valign="top",
        body_size=8.45,
    )

    c.add_legend_strip(
        [
            ("emerald", "I-Side BootROM / Hit"),
            ("cyan", "★ L1 I$ / 32K XIP$ / Core L0"),
            ("blue", "1.5-LSU + STB Fwd"),
            ("violet", "ST7735S Priority DMA (M2)"),
            ("amber", "64K 0-Inv L2 (WBB+PF) / DDR3"),
            ("rose", "I08 Guard / Canaries / Rescue"),
        ],
        "Split I-Side (44 BSRAM) & D-Side (82 BSRAM) | 260/340 SoC BSRAM | 5/5 0 TNS @ 10.000 MHz",
    )
    return c


def run_consistency_qa(out_dir: str) -> List[str]:
    """Automated single-source consistency checks across SVGs, docs/arch/*.md, RTL, XML & STA."""
    issues: List[str] = []
    bench_root = os.path.abspath(os.path.join(SCRIPT_DIR, "..", "..", ".."))
    arch_dir = os.path.join(bench_root, "docs", "arch")

    # 1. Verify Diagram 01 places L0 strictly in Layer 1 (y < 498) and NEVER as a Layer 2 card (y > 588)
    d1_path = os.path.join(out_dir, "01_w1_mcu_soc_architecture.svg")
    d1_root = ET.parse(d1_path).getroot()
    l0_in_core = False
    for el in d1_root.iter():
        if el.tag.endswith("text"):
            txt = "".join(el.itertext())
            y = float(el.attrib.get("y", "0"))
            if ("Core-Internal L0/DTCM" in txt or "mosaic_tile_l0" in txt) and y < 498.0:
                l0_in_core = True
            if "Hybrid mosaic_tile_l0" in txt and y > 588.0:
                issues.append(f"consistency: Diagram 01 has external L0 card in Layer 2 at y={y}: '{txt}'")
    if not l0_in_core:
        issues.append("consistency: Diagram 01 missing Core-Internal L0/DTCM inside Layer 1 u_cpu (y < 498)")

    # 2. Verify Diagram 04 M2 LCD DMA bypasses Core-Internal L0 and connects directly to L2 via Hub
    d4_path = os.path.join(out_dir, "04_memory_xip_l0_l2_ddr3_datapath.svg")
    with open(d4_path, "r", encoding="utf-8") as f:
        d4_txt = f.read()
    for req_tok in ("M2 -&gt; Hub -&gt; L2 (No L0)", "82 BSRAM (32+34+16)", "0x4003_F000", "2048 lines × 32B"):
        if req_tok not in d4_txt:
            issues.append(f"consistency: Diagram 04 missing required token '{req_tok}'")

    # 3. Verify ZERO stale/dead contradictions across all 4 SVGs and all 4 docs/arch/*.md
    forbidden_tokens = [
        "tang_wb_interconnect",
        "tang_tile_l0_wb_bridge",
        "1024x64B",
        "1024 × 64B",
        "1024 lines × 64 B",
        "1024 lines × 64B",
        "4-slot",
        "4-Slot",
        "x24..x27",
        "x24..27",
        "TOS>4",
        "TOS&gt;4",
        "0000_1107",
        "vputest 6/6",
        "3×8 AXI4",
        "3x8 AXI4",
        "48 BSRAM",
        "48× SDPB",
        "12.500 MHz",
        "20.833 MHz",
        "10.42 MHz",
        "6.25 MHz",
        "167 MB/s",
        "200 MB/s",
        "50b BTB",
        "(50b)",
        "+0xB0..C0",
        "12-bit gen",
        "25.000 MHz",
        "12.5 MHz",
        "4× DSP/FP",
        "4x DSP/FP",
        "100,767",
        "259/340",
    ]
    scan_files = [
        os.path.join(out_dir, "01_w1_mcu_soc_architecture.svg"),
        os.path.join(out_dir, "02_w1_mcu_core_shared_backend_pipeline.svg"),
        os.path.join(out_dir, "03_chimera_nano_microcode_frontend_flow.svg"),
        os.path.join(out_dir, "04_memory_xip_l0_l2_ddr3_datapath.svg"),
        os.path.join(arch_dir, "README.md"),
        os.path.join(arch_dir, "W1_MCU_FRAMEWORK_SPEC.md"),
        os.path.join(arch_dir, "CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md"),
        os.path.join(arch_dir, "MEMORY_XIP_CACHE_SPEC.md"),
    ]
    for fpath in scan_files:
        if not os.path.exists(fpath):
            issues.append(f"consistency: Missing file {fpath}")
            continue
        with open(fpath, "r", encoding="utf-8") as f:
            content = f.read()
        rel = os.path.relpath(fpath, bench_root)
        for tok in forbidden_tokens:
            if tok[0].isdigit():
                if re.search(r"(?<![0-9.])" + re.escape(tok), content):
                    issues.append(f"consistency: Stale/forbidden token '{tok}' found in {rel}")
            elif tok in content:
                issues.append(f"consistency: Stale/forbidden token '{tok}' found in {rel}")

    # 4. Cross-check RTL MISA + Gowin PnR/STA evidence parity
    pkg_path = os.path.join(bench_root, "rtl", "mcu_core", "mcu_core_pkg.sv")
    if os.path.exists(pkg_path):
        with open(pkg_path, "r", encoding="utf-8") as f:
            pkg_txt = f.read()
        if "64'h8000_0000_0000_1127" not in pkg_txt:
            issues.append("consistency: mcu_core_pkg.sv MISA_VAL != 64'h8000_0000_0000_1127")
    pnr_path = os.path.join(bench_root, "results", "evidence", "gowin_v4_pnr.rpt.txt")
    if os.path.exists(pnr_path):
        with open(pnr_path, "r", encoding="utf-8") as f:
            pnr_txt = f.read()
        for tok in ("101006/138240", "33477/139095", "260/340", "24/298", "0/138240"):
            if tok not in pnr_txt:
                issues.append(f"consistency: gowin_v4_pnr.rpt.txt missing expected v4.6 metric '{tok}'")
    sta_path = os.path.join(bench_root, "results", "evidence", "gowin_v4_sta.tr")
    if os.path.exists(sta_path):
        with open(sta_path, "r", encoding="utf-8") as f:
            sta_txt = f.read()
        if "10.000(MHz)" not in sta_txt or "78.125(MHz)" not in sta_txt:
            issues.append("consistency: gowin_v4_sta.tr missing expected 10.000/78.125 MHz clocks")
    return issues


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate W1-Chimera-MCU publication-grade SVG diagrams.")
    parser.add_argument("--out-dir", default=SCRIPT_DIR, help="Output directory for generated SVGs.")
    parser.add_argument("--qa", action="store_true", help="Run strict programmatic XML, geometry & single-source consistency QA checks.")
    args = parser.parse_args()

    os.makedirs(args.out_dir, exist_ok=True)
    builders = [
        ("01_w1_mcu_soc_architecture.svg", build_diagram_01),
        ("02_w1_mcu_core_shared_backend_pipeline.svg", build_diagram_02),
        ("03_chimera_nano_microcode_frontend_flow.svg", build_diagram_03),
        ("04_memory_xip_l0_l2_ddr3_datapath.svg", build_diagram_04),
    ]

    all_issues: List[str] = []
    for fname, fn in builders:
        canvas = fn()
        svg_text = canvas.render()
        out_path = os.path.join(args.out_dir, fname)
        with open(out_path, "w", encoding="utf-8") as f:
            f.write(svg_text)
        issues = canvas.run_qa(fname)
        status = "PASS" if not issues else f"FAIL ({len(issues)} issues)"
        print(f"[GEN] {fname}: {len(svg_text):,} B, {len(canvas.texts)} text nodes -> QA {status}")
        all_issues.extend(issues)

    if args.qa:
        c_issues = run_consistency_qa(args.out_dir)
        c_status = "PASS" if not c_issues else f"FAIL ({len(c_issues)} issues)"
        print(f"[QA] Single-Source RTL/XML/STA/Doc Consistency -> {c_status}")
        all_issues.extend(c_issues)

    if args.qa and all_issues:
        print("\n=== QA FAILURES ===", file=sys.stderr)
        for iss in all_issues:
            print(f"  - {iss}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
