# file: viz/overlays.py
# Purpose: small, reusable annotations/overlays operating on Matplotlib Axes.

from __future__ import annotations
from typing import Dict, Any, Iterable, Optional
import numpy as np
import matplotlib.pyplot as plt

def connect_bar_tops(ax: plt.Axes, which: str | None = None, stacked: bool = False,
                     marker: str = "o", linewidth: float = 2.0, **plot_kwargs):
    """
    Draw a line through the tops of bars on an axes.
    which: None -> all series; or a label to filter bars by their label.
    stacked: if True, connect the stack top; else connect each series separately.
    """
    bars = [p for p in ax.patches if isinstance(p, plt.Rectangle)]
    if not bars:
        return {"ax": ax, "line": None}
    # Group by x center; for grouped bars use left+width/2
    by_x = {}
    for b in bars:
        if which and b.get_label() != which:
            continue
        x = b.get_x() + b.get_width() / 2
        by_x.setdefault(round(x, 6), []).append(b)
    xs, ys = [], []
    for x, group in sorted(by_x.items()):
        if stacked:
            top = max([g.get_y() + g.get_height() for g in group])
        else:
            # choose the first bar in group (use 'which' to target a series)
            top = sorted(group, key=lambda r: r.get_x())[0].get_y() + sorted(group, key=lambda r: r.get_x())[0].get_height()
        xs.append(x); ys.append(top)
    ln, = ax.plot(xs, ys, marker=marker, linewidth=linewidth, **plot_kwargs)
    return {"ax": ax, "line": ln}

def add_ref_lines(ax: plt.Axes, h: Iterable[float] | None = None, v: Iterable[float] | None = None, **kwargs):
    artists = []
    if h:
        for y in h:
            artists.append(ax.axhline(y, **kwargs))
    if v:
        for x in v:
            artists.append(ax.axvline(x, **kwargs))
    return {"ax": ax, "artists": artists}

def label_last_points(ax: plt.Axes, offset: tuple[int,int] = (5,0), fontsize: int | None = None):
    """
    Label last (rightmost) point of each Line2D in the axes.
    """
    artists = []
    for ln in ax.lines:
        label = ln.get_label()
        if label.startswith("_"):
            # matplotlib's "no legend entry" convention -- covers internal/auto lines
            # like axhline/axvline (from add_ref_lines) that also live in ax.lines
            continue
        x, y = ln.get_xdata(), ln.get_ydata()
        if len(x) == 0:
            continue
        artists.append(ax.annotate(label, xy=(x[-1], y[-1]),
                                   xytext=offset, textcoords="offset points",
                                   fontsize=fontsize, color=ln.get_color(),
                                   va="center"))
    return {"ax": ax, "artists": artists}

def highlight_range(ax: plt.Axes, x: tuple[float,float] | None = None, y: tuple[float,float] | None = None,
                    alpha: float = 0.1, **kwargs):
    if x:
        ax.axvspan(x[0], x[1], alpha=alpha, **kwargs)
    if y:
        ax.axhspan(y[0], y[1], alpha=alpha, **kwargs)
    return {"ax": ax}

