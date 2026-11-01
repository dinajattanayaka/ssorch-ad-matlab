# file: labels.py
# Purpose: Centralized label/legend prettification and defaults.

import re
from typing import Dict, Tuple, List

def _pretty_metric(name: str) -> str:
    """
    Turn 'LatencyP95_mean' -> 'Latency P95 (mean)'
    """
    if not isinstance(name, str):
        return str(name)
    # insert space before capital letters that follow lowercase
    s = re.sub(r'(?<=[a-z])(?=[A-Z])', ' ', name)
    # replace common suffix tokens
    s = s.replace("_", " ")
    s = re.sub(r"\bmean\b", "(mean)", s, flags=re.I)
    s = re.sub(r"\bmax\b", "(max)", s, flags=re.I)
    s = re.sub(r"\bmin\b", "(min)", s, flags=re.I)
    s = re.sub(r"\bp95\b", "P95", s, flags=re.I)
    s = re.sub(r"\bp99\b", "P99", s, flags=re.I)
    return s.strip()

def format_labels(
    x: str,
    y: List[str],
    labels_map: Dict[str, str] | None = None,
    xlabel: str | None = None,
    ylabel: str | None = None,
    legend_title: str | None = None,
) -> Tuple[str, str, Dict[str, str], str]:
    """
    Compute pretty axis labels and legend entries.

    Returns:
        xlabel_str, ylabel_str, legend_labels_map, legend_title_str
    """
    labels_map = labels_map or {}
    legend_labels = {}
    for m in y:
        legend_labels[m] = labels_map.get(m, _pretty_metric(m))

    xlabel_str = xlabel or labels_map.get(x, _pretty_metric(x))
    if ylabel:
        ylabel_str = ylabel
    else:
        ylabel_str = "Value" if len(y) > 1 else labels_map.get(y[0], _pretty_metric(y[0]))
    legend_title_str = legend_title or ("Metric" if len(y) > 1 else "")

    return xlabel_str, ylabel_str, legend_labels, legend_title_str

