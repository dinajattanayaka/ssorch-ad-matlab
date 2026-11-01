# file: viz/geoms/bar_clustered.py
from __future__ import annotations
import numpy as np
import pandas as pd
import matplotlib.pyplot as plt
from typing import Dict, Any
from ..options import apply_axes_options, apply_legend

def bar_clustered(
    ax: plt.Axes,
    df_long: pd.DataFrame,           # columns: x (category), value, line (series)
    xlabel: str = "", ylabel: str = "", title: str = "",
    style_map: Dict[str, Dict[str, str]] | None = None,
    legend: Dict[str, Any] | None = None,
    axes: Dict[str, Any] | None = None,
    bar: Dict[str, Any] | None = None,
    stacked: bool = False,
    as_percent: bool = False,
) -> Dict[str, Any]:
    artists = {"bars": []}
    if df_long.empty:
        ax.set_title(title or "No data"); return {"ax": ax, "legend": None, "artists": artists}

    bar = bar or {}
    width = bar.get("width", 0.8)
    edgecolor = bar.get("edgecolor", None)
    linewidth = bar.get("linewidth", 0)

    # Ensure categorical order
    x_levels = list(pd.unique(df_long["x"]))
    series = list(pd.unique(df_long["line"]))
    x_pos = np.arange(len(x_levels))

    if as_percent:
        # normalize within each x over series
        totals = df_long.groupby("x")["value"].transform(lambda s: s.sum() if s.sum() != 0 else 1.0)
        df_long = df_long.assign(value=df_long["value"] / totals * 100.0)

    if stacked:
        bottom = np.zeros(len(x_levels))
        for s in series:
            sub = df_long[df_long["line"] == s].set_index("x").reindex(x_levels)
            vals = sub["value"].to_numpy()
            color = (style_map or {}).get(s, {}).get("color", None)
            b = ax.bar(x_pos, vals, width=width, bottom=bottom, label=str(s),
                       color=color, edgecolor=edgecolor, linewidth=linewidth)
            artists["bars"].append(b)
            bottom = bottom + np.nan_to_num(vals)
    else:
        n = len(series); group_w = width
        bar_w = group_w / max(n, 1)
        offsets = np.linspace(-group_w/2 + bar_w/2, group_w/2 - bar_w/2, n)
        for s, off in zip(series, offsets):
            sub = df_long[df_long["line"] == s].set_index("x").reindex(x_levels)
            vals = sub["value"].to_numpy()
            color = (style_map or {}).get(s, {}).get("color", None)
            b = ax.bar(x_pos + off, vals, width=bar_w, label=str(s),
                       color=color, edgecolor=edgecolor, linewidth=linewidth)
            artists["bars"].append(b)

    ax.set_xticks(x_pos); ax.set_xticklabels(x_levels, rotation=0)
    ax.set_xlabel(xlabel); ax.set_ylabel(ylabel)
    if title: ax.set_title(title)

    apply_axes_options(ax, axes)
    leg = apply_legend(ax, {"show": True, **(legend or {})}, default_loc="outside_right")
    return {"ax": ax, "legend": leg, "artists": artists}

