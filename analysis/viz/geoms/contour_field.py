# file: viz/geoms/contour_field.py
from __future__ import annotations
import numpy as np
import pandas as pd
import matplotlib.pyplot as plt
from typing import Dict, Any, Optional, Tuple
from ..options import apply_axes_options, apply_colorbar

def contour_field_from_points(
    ax: plt.Axes,
    df: pd.DataFrame,
    xcol: str,
    ycol: str,
    metric: str,
    *,
    # grid / interpolation
    grid_n: int = 200,
    levels: Optional[np.ndarray] = None,
    vmin: Optional[float] = None,
    vmax: Optional[float] = None,
    cmap: str = "viridis",
    round_to: int = 3,                  # round keys before grouping
    agg: str = "mean",                  # aggregation per (x,y)
    # domain masking (e.g., simplex x + y <= 1)
    mask_simplex: bool = False,
    simplex_threshold: float = 1.0,     # mask when x + y > threshold
    # decorations
    title: str = "",
    xlabel: Optional[str] = None,
    ylabel: Optional[str] = None,
    axes: Dict[str, Any] | None = None,
    colorbar: Dict[str, Any] | None = None,
    # show/hide the actual points
    show_points: bool = True,
    point_kwargs: Dict[str, Any] | None = None,
) -> Dict[str, Any]:
    """
    Interpolate scattered (xcol, ycol) -> metric onto a grid and draw filled contours.
    Uses SciPy griddata if available; otherwise falls back to Matplotlib triangulation.
    If linear interpolation leaves NaNs (outside convex hull), fills with nearest.
    """
    artists: Dict[str, Any] = {}

    if df.empty:
        ax.set_title(title or "No data")
        return {"ax": ax, "legend": None, "artists": artists}

    # 1) Mean per (x,y) (or other agg)
    df2 = df.copy()
    df2[xcol] = df2[xcol].round(round_to)
    df2[ycol] = df2[ycol].round(round_to)

    if agg == "mean":
        g = df2.groupby([xcol, ycol], as_index=False).agg(rate=(metric, "mean"))
    else:
        g = df2.groupby([xcol, ycol], as_index=False).agg(rate=(metric, agg))

    x = g[xcol].to_numpy()
    y = g[ycol].to_numpy()
    z = g["rate"].to_numpy()

    # 2) Build grid
    gx, gy = np.meshgrid(
        np.linspace(float(np.min(x)), float(np.max(x)), grid_n),
        np.linspace(float(np.min(y)), float(np.max(y)), grid_n),
    )

    # 3) Interpolate to grid (linear), fill holes by nearest
    Z = None
    try:
        # Preferred: SciPy griddata
        from scipy.interpolate import griddata  # type: ignore
        Z_lin = griddata(np.c_[x, y], z, (gx, gy), method="linear")
        Z_nnr = griddata(np.c_[x, y], z, (gx, gy), method="nearest")
        Z = np.where(np.isnan(Z_lin), Z_nnr, Z_lin)
    except Exception:
        # Fallback: Matplotlib triangulation + nearest fill (simple, robust)
        import matplotlib.tri as mtri
        tri = mtri.Triangulation(x, y)
        lin_itp = mtri.LinearTriInterpolator(tri, z)
        Z_lin = lin_itp(gx, gy)
        # simple nearest fill (vectorized-ish): for NaNs, pick nearest sample
        Z = np.asarray(Z_lin)
        if np.isnan(Z).any():
            pts = np.c_[x, y]
            grid_pts = np.c_[gx[np.isnan(Z)], gy[np.isnan(Z)]]
            # brute-force nearest (OK for ~40k grid points × ~few hundred samples)
            d2 = ((grid_pts[:, None, :] - pts[None, :, :]) ** 2).sum(axis=2)
            nn_idx = d2.argmin(axis=1)
            Z[np.isnan(Z)] = z[nn_idx]

    # 4) Optional domain mask (e.g., simplex)
    if mask_simplex:
        mask = (gx + gy) > simplex_threshold
        Z = np.ma.array(Z, mask=mask)

    # 5) Levels & draw
    lo = float(np.nanmin(Z)) if vmin is None else vmin
    hi = float(np.nanmax(Z)) if vmax is None else vmax
    if levels is None:
        levels = np.linspace(lo, hi, 11)

    cf = ax.contourf(gx, gy, Z, levels=levels, cmap=cmap, vmin=lo, vmax=hi)
    cl = ax.contour(gx, gy, Z, levels=levels, colors="k", linewidths=0.4, alpha=0.6)
    artists["contourf"] = cf
    artists["contour"] = cl

    # 6) Optional: overlay actual sample points
    if show_points:
        pk = {"s": 18, "c": "white", "edgecolors": "black", "linewidths": 0.4, "alpha": 0.9, "zorder": 3}
        if point_kwargs:
            pk.update(point_kwargs)
        pts = ax.scatter(x, y, **pk)
        artists["points"] = pts

    # Labels & cosmetics
 
    if xlabel is not None:
        ax.set_xlabel(xlabel)
    if ylabel is not None:
        ax.set_ylabel(ylabel)

    if title:
        ax.set_title(title)

    apply_axes_options(ax, axes)
    cbar = apply_colorbar(cf, ax, colorbar or {"show": True, "label": metric})
    artists["colorbar"] = cbar

    return {"ax": ax, "legend": None, "artists": artists}

