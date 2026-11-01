# file: viz/options.py
# Purpose: Consistent application of axes/legend/colorbar options across geoms.

from __future__ import annotations
from typing import Dict, Any, Iterable, Optional
import matplotlib.pyplot as plt

def apply_axes_options(ax: plt.Axes, cfg: Dict[str, Any] | None) -> None:
    if not cfg:
        return
    # Limits & scales
    if "xlim" in cfg and cfg["xlim"] is not None:
        ax.set_xlim(*cfg["xlim"])
    if "ylim" in cfg and cfg["ylim"] is not None:
        ax.set_ylim(*cfg["ylim"])
    if "xscale" in cfg and cfg["xscale"]:
        ax.set_xscale(cfg["xscale"])
    if "yscale" in cfg and cfg["yscale"]:
        ax.set_yscale(cfg["yscale"])
    # Ticks & labels
    if "xticks" in cfg and cfg["xticks"] is not None:
        ax.set_xticks(cfg["xticks"])
    if "yticks" in cfg and cfg["yticks"] is not None:
        ax.set_yticks(cfg["yticks"])
    if "xticklabels" in cfg and cfg["xticklabels"] is not None:
        ax.set_xticklabels(cfg["xticklabels"])
    if "yticklabels" in cfg and cfg["yticklabels"] is not None:
        ax.set_yticklabels(cfg["yticklabels"])
    # Grid
    grid = cfg.get("grid", None)
    if isinstance(grid, bool):
        ax.grid(grid)
    elif isinstance(grid, dict):
        ax.grid(True, **{k: v for k, v in grid.items() if k in {"axis", "which", "linewidth", "linestyle", "alpha"}})
    # Spines
    sp = cfg.get("spines", None)
    if isinstance(sp, dict):
        for side, on in sp.items():
            if hasattr(ax.spines, side):
                ax.spines[side].set_visible(bool(on))
    # Tick params
    tp = cfg.get("tick_params", None)
    if isinstance(tp, dict):
        ax.tick_params(**tp)

def apply_legend(ax: plt.Axes, cfg: Dict[str, Any] | None, default_loc: str = "outside_right"):
    if not cfg or not cfg.get("show", True):
        return None
    loc = cfg.get("loc", default_loc)
    kwargs = {k: v for k, v in cfg.items() if k not in {"show", "loc"}}
    if loc == "outside_right":
        leg = ax.legend(loc="upper left", bbox_to_anchor=(1.02, 1), **kwargs)
    else:
        leg = ax.legend(loc=loc, **kwargs)
    if leg and leg.get_title():
        try:
            leg.get_title().set_fontweight("semibold")
        except Exception:
            pass
    return leg

def apply_colorbar(im, ax: plt.Axes, cfg: Dict[str, Any] | None):
    if cfg is False:
        return None
    cfg = dict(cfg or {})  # copy: never mutate the caller's config dict
    show = cfg.pop("show", True)
    if not show:
        return None
    cbar = plt.colorbar(im, ax=ax, **{k: v for k, v in cfg.items() if k in {"fraction","pad","shrink","aspect","orientation"}})
    label = cfg.get("label", "")
    if label:
        cbar.set_label(label)
    return cbar

