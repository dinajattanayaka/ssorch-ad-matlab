# file: viz/geoms/density2d.py
from __future__ import annotations
import numpy as np
import pandas as pd
import matplotlib.pyplot as plt
from typing import Dict, Any, Callable
from ..options import apply_axes_options, apply_colorbar

def density2d(
    ax: plt.Axes,
    df: pd.DataFrame,               # columns must include xcol, ycol; optional 'value' if reduce='mean'
    xcol: str, ycol: str,
    title: str = "", xlabel: str = "", ylabel: str = "",
    hexbin: Dict[str, Any] | None = None,
    axes: Dict[str, Any] | None = None,
    colorbar: Dict[str, Any] | None = None,
) -> Dict[str, Any]:
    """
    2D density via hexbin (fast, publication-friendly).
    hexbin options:
      gridsize (int), cmap, bins ("log" | int), reduce ("count" | "mean"), mincnt
    If reduce="mean", the dataframe must have a 'value' column to average.
    """
    artists = {}
    if df.empty:
        ax.set_title(title or "No data"); return {"ax": ax, "legend": None, "artists": artists}

    hb = hexbin or {}
    gridsize = hb.get("gridsize", 40)
    cmap = hb.get("cmap", "viridis")
    bins = hb.get("bins", None)
    mincnt = hb.get("mincnt", 1)
    reduce = hb.get("reduce", "count")

    if reduce == "mean":
        import numpy as np
        reducer = np.mean
        C = df["value"].to_numpy()
    else:
        reducer = None
        C = None

    im = ax.hexbin(df[xcol], df[ycol], C=C, gridsize=gridsize, cmap=cmap,
                   bins=bins, mincnt=mincnt, reduce_C_function=reducer)
    artists["hexbin"] = im

    ax.set_xlabel(xlabel or xcol); ax.set_ylabel(ylabel or ycol)
    if title: ax.set_title(title)

    apply_axes_options(ax, axes)
    cbar = apply_colorbar(im, ax, colorbar or {"show": True})
    artists["colorbar"] = cbar
    return {"ax": ax, "legend": None, "artists": artists}

