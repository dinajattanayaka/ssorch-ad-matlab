# file: themes.py
# Purpose: Publication-quality theming for matplotlib with a few presets.

from matplotlib import rcParams

THEMES = {
    "pub_default": {
        "figure.figsize": (7.0, 4.0),
        "figure.dpi": 140,
        "savefig.dpi": 300,
        "axes.titlesize": 12,
        "axes.labelsize": 11,
        "axes.titleweight": "semibold",
        "axes.spines.top": False,
        "axes.spines.right": False,
        "axes.grid": True,
        "grid.alpha": 0.2,
        "grid.linestyle": "-",
        "xtick.labelsize": 10,
        "ytick.labelsize": 10,
        "legend.fontsize": 10,
        "legend.frameon": False,
        "lines.linewidth": 2.0,
        "lines.markersize": 5.0,
        "font.family": "DejaVu Sans",
    },
    "talk_dark": {
        "figure.figsize": (7.5, 4.5),
        "figure.dpi": 140,
        "savefig.dpi": 300,
        "axes.titlesize": 14,
        "axes.labelsize": 12,
        "axes.titleweight": "semibold",
        "axes.facecolor": "#111111",
        "figure.facecolor": "#111111",
        "axes.edgecolor": "#dddddd",
        "axes.labelcolor": "#dddddd",
        "xtick.color": "#dddddd",
        "ytick.color": "#dddddd",
        "axes.spines.top": False,
        "axes.spines.right": False,
        "axes.grid": True,
        "grid.alpha": 0.25,
        "grid.color": "#666666",
        "legend.fontsize": 10,
        "legend.frameon": False,
        "lines.linewidth": 2.4,
        "lines.markersize": 6.0,
        "font.family": "DejaVu Sans",
    },
    "grayscale": {
        "figure.figsize": (7.0, 4.0),
        "figure.dpi": 140,
        "savefig.dpi": 300,
        "axes.titlesize": 12,
        "axes.labelsize": 11,
        "axes.titleweight": "semibold",
        "axes.grid": True,
        "grid.alpha": 0.25,
        "grid.linestyle": "-",
        "legend.fontsize": 10,
        "legend.frameon": False,
        "lines.linewidth": 2.0,
        "lines.markersize": 5.0,
        "font.family": "DejaVu Sans",
        "image.cmap": "Greys",
    },
}

def apply_theme(name: str = "pub_default") -> None:
    """
    Apply a named matplotlib theme (in-place rcParams update).
    """
    theme = THEMES.get(name, THEMES["pub_default"])
    rcParams.update(theme)

