# file: viz/engine.py
from __future__ import annotations
from typing import Dict, Any
import matplotlib.pyplot as plt
import pandas as pd

from .stats import compute_series
from .style import style_catalog
from .labels import format_labels
from .geoms import lines_overlay, heatmap_dense, bar_clustered, scatter_points, density2d

PLOT_DEFS = {
    "lines_overlay": lines_overlay,
    "heatmap_dense": heatmap_dense,
    "bar_clustered": bar_clustered,
    "scatter_points": scatter_points,
    "density2d": density2d,
}

def plot_from_spec(spec: Dict[str, Any]):
    kind = spec.get("kind","lines_overlay")
    data = spec["data"]; x = spec["x"]; y = spec.get("y")  # not needed by density2d unless hexbin reduce="mean"
    param2 = spec.get("param2", None)
    stat = spec.get("stat", None)
    figsize = spec.get("figsize", None)
    title = spec.get("title","")
    xlabel = spec.get("xlabel", None); ylabel = spec.get("ylabel", None)
    labels_map = spec.get("labels", None)
    legend = spec.get("legend", None)
    axes = spec.get("axes", None)

    # Prepare tidy for geoms that expect long format
    if kind in {"lines_overlay","bar_clustered","scatter_points"}:
        if y is None:
            raise ValueError(f"plot_from_spec: kind={kind!r} requires spec['y']")
        tidy = compute_series(data, x=x, y=y, param2=param2, stat=stat)
        ys = [y] if isinstance(y, str) else list(y)
        xlabel_str, ylabel_str, legend_labels, legend_title_str = format_labels(x, ys, labels_map, xlabel, ylabel, spec.get("legend_title", None))

        fig, ax = plt.subplots(figsize=figsize)
        # rename legend labels for prettier text
        tidy = tidy.replace({"line": legend_labels})
        # style_map must be keyed by the same (post-rename) values the geoms group by
        style_map = style_catalog(tidy["line"].unique().tolist()) if not tidy.empty else {}
        if kind == "lines_overlay":
            res = lines_overlay(ax, tidy, xlabel=xlabel_str, ylabel=ylabel_str, title=title,
                                style_map=style_map, legend=legend, axes=axes,
                                line=spec.get("line", None), ribbon=spec.get("ribbon", None),
                                dedupe_x=spec.get("dedupe_x","mean"))
        elif kind == "bar_clustered":
            res = bar_clustered(ax, tidy, xlabel=xlabel_str, ylabel=ylabel_str, title=title,
                                style_map=style_map, legend=legend, axes=axes,
                                bar=spec.get("bar", None),
                                stacked=spec.get("stacked", False),
                                as_percent=spec.get("as_percent", False))
        else:  # scatter_points
            res = scatter_points(ax, tidy, xlabel=xlabel_str, ylabel=ylabel_str, title=title,
                                 style_map=style_map, legend=legend, axes=axes,
                                 scatter=spec.get("scatter", None),
                                 ycol=spec.get("ycol", None))
        fig.tight_layout(); return fig

    # Heatmap or density2d
    fig, ax = plt.subplots(figsize=figsize)
    if kind == "heatmap_dense":
        if y is None:
            raise ValueError("plot_from_spec: kind='heatmap_dense' requires spec['y'] (the metric to aggregate into cells)")
        # If tidy already contains x/param2/value, pass directly; else map from original df
        if isinstance(data, pd.DataFrame) and stat is None and isinstance(y, str) and all(c in data.columns for c in [x, param2, y]):
            df2d = data[[x,param2,y]].rename(columns={y:"value"})
        else:
            # compute_series always renames the x-axis column to literal "x";
            # rename it back to match the direct-passthrough branch's column names.
            df2d = compute_series(data, x=x, y=y, param2=param2, stat=stat).rename(columns={"x": x})
        heatmap_dense(ax, df2d, x=x, y=param2, z="value",
                      title=title, xlabel=xlabel or x, ylabel=ylabel or param2,
                      heatmap=spec.get("heatmap", None),
                      axes=axes,
                      colorbar=spec.get("colorbar", None))
    elif kind == "density2d":
        df = spec["data"] if isinstance(spec["data"], pd.DataFrame) else list(spec["data"].values())[0]
        xcol = spec.get("xcol", x); ycol = spec.get("ycol", param2)
        hexbin_cfg = spec.get("hexbin", None)
        if hexbin_cfg and hexbin_cfg.get("reduce") == "mean" and "value" not in df.columns:
            if not (isinstance(y, str) and y in df.columns):
                raise ValueError(
                    "density2d: hexbin reduce='mean' needs a 'value' column to average; "
                    "pass spec['y'] as the column name to average, or include a literal 'value' column in the data."
                )
            df = df.rename(columns={y: "value"})
        density2d(ax, df, xcol=xcol, ycol=ycol, title=title, xlabel=xlabel or xcol, ylabel=ylabel or ycol,
                  hexbin=hexbin_cfg, axes=axes, colorbar=spec.get("colorbar", None))
    else:
        raise ValueError(f"Unknown kind: {kind}")
    fig.tight_layout(); return fig

