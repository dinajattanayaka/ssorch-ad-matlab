# file: viz/geoms/heatmap_dense.py
from __future__ import annotations

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt
from matplotlib.colors import LogNorm
from typing import Dict, Any, Optional

from ..options import apply_axes_options, apply_colorbar

def heatmap_dense(
    ax: plt.Axes,
    df_2d: pd.DataFrame,
    x: str,
    y: str,
    z: str,
    title: Optional[str] = None,          # <-- None means “don’t set”
    xlabel: Optional[str] = None,         # <-- None means “don’t set”
    ylabel: Optional[str] = None,         # <-- None means “don’t set”
    # options
    heatmap: Optional[Dict[str, Any]] = None,
    axes: Optional[Dict[str, Any]] = None,
    colorbar: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """
    Render a dense heatmap from a long dataframe.
    df_2d must contain columns x, y, z (repeats at the same (x,y) are averaged).
    """
    artists: Dict[str, Any] = {}
    if df_2d.empty:
        if title:
            ax.set_title(title)
        return {"ax": ax, "legend": None, "artists": artists}

    heatmap = heatmap or {}
    cmap = heatmap.get("cmap", "viridis")
    vmin = heatmap.get("vmin", None)
    vmax = heatmap.get("vmax", None)
    log_norm = heatmap.get("log_norm", False)
    interpolation = heatmap.get("interpolation", "nearest")
    origin = heatmap.get("origin", "lower")  # Cartesian default: (0,0) bottom-left

    # Pivot & sort so ticks match matrix layout
    table = (
        df_2d.pivot_table(index=y, columns=x, values=z, aggfunc="mean")
            .sort_index(axis=0)   # y ascending
            .sort_index(axis=1)   # x ascending
    )
    y_vals = table.index.to_list()
    x_vals = table.columns.to_list()
    Z = table.values

    norm = LogNorm(vmin=vmin, vmax=vmax) if log_norm else None
    im = ax.imshow(
        Z, aspect="auto", cmap=cmap,
        vmin=(None if log_norm else vmin), vmax=(None if log_norm else vmax), norm=norm,
        origin=origin, interpolation=interpolation,
    )
    artists["image"] = im

    # Tick labels at bin centers
    ax.set_xticks(np.arange(len(x_vals)))
    ax.set_xticklabels(x_vals, rotation=45, ha="right")
    ax.set_yticks(np.arange(len(y_vals)))
    ax.set_yticklabels(y_vals)

    # Only set labels/titles if provided (not None)
    if xlabel is not None:
        ax.set_xlabel(xlabel or x)
    if ylabel is not None:
        ax.set_ylabel(ylabel or y)
    if title:
        ax.set_title(title)

    apply_axes_options(ax, axes)

    # Shared-colorbar-friendly: only add if requested
    cb_cfg = colorbar or {"show": True}
    if cb_cfg.get("show", True):
        cbar = apply_colorbar(im, ax, cb_cfg)
        artists["colorbar"] = cbar
    else:
        artists["colorbar"] = None

    return {"ax": ax, "legend": None, "artists": artists}

