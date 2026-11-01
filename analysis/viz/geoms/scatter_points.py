# file: viz/geoms/scatter_points.py
from __future__ import annotations
import pandas as pd
import matplotlib.pyplot as plt
from typing import Dict, Any
from ..options import apply_axes_options, apply_legend

def scatter_points(
    ax: plt.Axes,
    df: pd.DataFrame,                 # columns: x, value (or y), optional 'line'
    xlabel: str = "", ylabel: str = "", title: str = "",
    style_map: Dict[str, Dict[str, str]] | None = None,
    legend: Dict[str, Any] | None = None,
    axes: Dict[str, Any] | None = None,
    scatter: Dict[str, Any] | None = None,
    ycol: str | None = None,          # if provided, use (x, ycol); else (x, value)
) -> Dict[str, Any]:
    artists = {"points": []}
    if df.empty:
        ax.set_title(title or "No data"); return {"ax": ax, "legend": None, "artists": artists}

    scatter = scatter or {}
    s = scatter.get("size", 20)
    alpha = scatter.get("alpha", 0.6)

    has_series = "line" in df.columns
    groups = df.groupby("line") if has_series else [(None, df)]

    for key, sub in groups:
        color = (style_map or {}).get(key, {}).get("color", None)
        marker = (style_map or {}).get(key, {}).get("marker", "o")
        x = sub["x"]
        y = sub[ycol] if ycol and ycol in sub.columns else sub.get("value", sub.iloc[:,1])
        pts = ax.scatter(x, y, s=s, alpha=alpha, label=(None if key is None else str(key)),
                         marker=marker, color=color)
        artists["points"].append(pts)

    ax.set_xlabel(xlabel); ax.set_ylabel(ylabel)
    if title: ax.set_title(title)

    apply_axes_options(ax, axes)
    leg = apply_legend(ax, {"show": has_series, **(legend or {})}, default_loc="outside_right")
    return {"ax": ax, "legend": leg, "artists": artists}

