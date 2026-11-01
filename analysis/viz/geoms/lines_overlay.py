# file: viz/geoms/lines_overlay.py
from __future__ import annotations
import pandas as pd
import matplotlib.pyplot as plt
from typing import Dict, Any, Optional
from ..options import apply_axes_options, apply_legend


def lines_overlay(
    ax: plt.Axes,
    df_long: pd.DataFrame,
    xlabel: str = "",
    ylabel: str = "",
    title: str = "",
    legend_title: str = "",
    style_map: Dict[str, Dict[str, Any]] | None = None,
    # options dicts
    legend: Dict[str, Any] | None = None,
    axes: Dict[str, Any] | None = None,
    line: Dict[str, Any] | None = None,
    ribbon: Dict[str, Any] | None = None,
    # behavior
    dedupe_x: str | None = "mean",  # "mean" | "median" | None
) -> Dict[str, Any]:
    """
    Plot tidy long data with columns: x, value, line, [lower], [upper].

    - Respects marker styling from style_map:
      color, linestyle, marker, markersize, markerfacecolor, markeredgecolor, markeredgewidth, fillstyle, zorder.
    - Uses Matplotlib 'markevery' so markers appear at a fixed interval without a separate scatter call.
    - If 'lower' and 'upper' exist, draws a ribbon with alpha from `ribbon`.
    """
    artists = {"lines": [], "ribbons": []}

    if df_long.empty:
        ax.set_title(title or "No data")
        return {"ax": ax, "legend": None, "artists": artists}

    # Collapse duplicate x within each series if requested
    if dedupe_x:
        reducers = {"value": dedupe_x}
        if {"lower", "upper"}.issubset(df_long.columns):
            reducers.update({"lower": dedupe_x, "upper": dedupe_x})
        df_long = (
            df_long
            .groupby(["line", "x"], as_index=False, dropna=False)
            .agg(reducers)
        )

    # Global line options (can be overridden per-series via style_map)
    lw = (line or {}).get("linewidth", 2.0)
    markevery = (line or {}).get("marker_every", None)  # int or sequence or None
    alpha_line = (line or {}).get("alpha", 1.0)

    rib_alpha = (ribbon or {}).get("alpha", 0.15)

    for key, sub in df_long.groupby("line", sort=False):
        sub = sub.sort_values("x")

        style = (style_map or {}).get(key, {})
        color = style.get("color", None)
        ls = style.get("linestyle", "-")
        marker = style.get("marker", None)
        msize = style.get("markersize", None)
        mfc = style.get("markerfacecolor", None)   # set to "none" for hollow
        mec = style.get("markeredgecolor", None)   # default: uses line color
        mew = style.get("markeredgewidth", None)
        fillstyle = style.get("fillstyle", None)
        zorder = style.get("zorder", None)

        # Build kwargs for ax.plot
        plot_kwargs: Dict[str, Any] = {
            "label": str(key),
            "linestyle": ls,
            "linewidth": lw,
            "alpha": alpha_line,
        }
        if color is not None:
            plot_kwargs["color"] = color
        if marker is not None:
            plot_kwargs["marker"] = marker
        if msize is not None:
            plot_kwargs["markersize"] = msize
        if mfc is not None:
            plot_kwargs["markerfacecolor"] = mfc
            # If explicitly hollow, ensure fillstyle is 'none' (helps some backends)
            if isinstance(mfc, str) and mfc.lower() == "none":
                plot_kwargs.setdefault("fillstyle", "none")
        if mec is not None:
            plot_kwargs["markeredgecolor"] = mec
        else:
            # If no explicit edge color, match the line color when provided
            if color is not None:
                plot_kwargs["markeredgecolor"] = color
        if mew is not None:
            plot_kwargs["markeredgewidth"] = mew
        if fillstyle is not None:
            plot_kwargs["fillstyle"] = fillstyle
        if zorder is not None:
            plot_kwargs["zorder"] = zorder
        if markevery is not None:
            plot_kwargs["markevery"] = markevery

        # Draw the line (and markers via markevery)
        ln, = ax.plot(sub["x"], sub["value"], **plot_kwargs)
        artists["lines"].append(ln)

        # Optional ribbon if bounds exist
        if {"lower", "upper"}.issubset(sub.columns):
            fb = ax.fill_between(
                sub["x"], sub["lower"], sub["upper"],
                color=ln.get_color(),
                alpha=rib_alpha,
                linewidth=0,
                zorder=(zorder - 1 if zorder is not None else None),
            )
            artists["ribbons"].append(fb)

    # Labels & title
    ax.set_xlabel(xlabel)
    ax.set_ylabel(ylabel)
    if title:
        ax.set_title(title)

    # Apply axes/legend options
    apply_axes_options(ax, axes)
    leg_cfg = {"show": True, "title": legend_title, **(legend or {})}
    legend_obj = apply_legend(ax, leg_cfg, default_loc="outside_right")

    return {"ax": ax, "legend": legend_obj, "artists": artists}

