# file: viz/__init__.py
from .engine import plot_from_spec, PLOT_DEFS
from .themes import apply_theme, THEMES
from .labels import format_labels
from .style import style_catalog, PALETTES, MARKERS, LINESTYLES
from .stats import compute_series
from .options import apply_axes_options, apply_legend, apply_colorbar
from .geoms import lines_overlay, heatmap_dense, bar_clustered, scatter_points, density2d, contour_field_from_points
from . import overlays

__all__ = [
    "plot_from_spec","PLOT_DEFS","apply_theme","THEMES",
    "format_labels","style_catalog","PALETTES","MARKERS","LINESTYLES",
    "compute_series","apply_axes_options","apply_legend","apply_colorbar",
    "lines_overlay","heatmap_dense","bar_clustered","scatter_points","density2d","contour_field_from_points",
    "overlays",
]

