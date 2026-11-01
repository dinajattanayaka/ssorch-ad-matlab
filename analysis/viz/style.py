# file: viz/style.py
# Purpose: Stable colors/markers/linestyles with palette selection.

from __future__ import annotations
from typing import Dict, Iterable

PALETTES = {
    "okabe_ito": ["#E69F00","#56B4E9","#F0E442","#009E73","#0072B2","#D55E00","#CC79A7","#999999"],
    "tableau10": ["#4E79A7","#F28E2B","#E15759","#76B7B2","#59A14F","#EDC948","#B07AA1","#FF9DA7","#9C755F","#BAB0AC"],
}

MARKERS = ["o","s","D","^","v","P","X","*","<",">","h","H"]
LINESTYLES = ["-","--","-.",":"]

def style_catalog(keys: Iterable[str], palette: str = "okabe_ito") -> Dict[str, Dict[str, str]]:
    keys = list(dict.fromkeys(keys))
    colors = PALETTES.get(palette, PALETTES["okabe_ito"])
    styles: Dict[str, Dict[str, str]] = {}
    for i, k in enumerate(sorted(keys, key=lambda z: str(z))):
        styles[k] = {
            "color": colors[i % len(colors)],
            "marker": MARKERS[i % len(MARKERS)],
            "linestyle": LINESTYLES[i % len(LINESTYLES)],
        }
    return styles

