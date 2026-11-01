# file: data.py
# Purpose: Apply filters/normalization uniformly to one DF or dict-of-DFs.

from __future__ import annotations
import pandas as pd
from typing import Dict, Any

def _apply_filters(df: pd.DataFrame, filters: Dict[str, Any] | None) -> pd.DataFrame:
    if not filters:
        return df
    out = df.copy()
    for col, spec in filters.items():
        if callable(spec):
            mask = spec(out[col])
        elif isinstance(spec, tuple) and len(spec) == 2:
            # a bare 2-tuple is the range syntax; use a list/set for a 2-value isin
            low, high = spec
            mask = out[col].between(low, high)
        elif isinstance(spec, (set, list, tuple)):
            mask = out[col].isin(spec)
        else:
            mask = out[col] == spec
        out = out[mask]
    return out

def _normalize_columns(df: pd.DataFrame, columns, method: str | None):
    if not method:
        return df
    out = df.copy()
    cols = [c for c in columns if c in out.columns]
    if method == "zscore":
        # a constant column has std==0; its numerator is also 0 everywhere, so
        # guard the denominator to 1 rather than emitting inf/NaN for it
        std = out[cols].std(ddof=0).replace(0, 1.0)
        out[cols] = (out[cols] - out[cols].mean()) / std
    elif method == "minmax":
        span = (out[cols].max() - out[cols].min()).replace(0, 1.0)
        out[cols] = (out[cols] - out[cols].min()) / span
    else:
        raise ValueError(f"Unknown normalize method: {method}")
    return out

def prepare_data(
    data: pd.DataFrame | Dict[str, pd.DataFrame],
    filters: Dict[str, Any] | None = None,
    normalize: str | None = None,
    metrics: list[str] | None = None,
):
    """
    Apply row filters and optional normalization to a DataFrame or dict-of-DFs.
    Normalization applies only to listed metric columns.
    """
    if isinstance(data, dict):
        result = {}
        for name, df in data.items():
            dfx = _apply_filters(df, filters)
            dfx = _normalize_columns(dfx, metrics or [], normalize)
            result[name] = dfx
        return result
    else:
        dfx = _apply_filters(data, filters)
        dfx = _normalize_columns(dfx, metrics or [], normalize)
        return dfx

