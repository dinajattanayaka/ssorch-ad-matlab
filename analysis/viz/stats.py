# file: viz/stats.py
from __future__ import annotations
import numpy as np
import pandas as pd
from typing import Dict, Any

def _z_for_level(level: float) -> float:
    table = {0.80: 1.282, 0.90: 1.645, 0.95: 1.960, 0.98: 2.326, 0.99: 2.576}
    return table.get(round(level, 2), 1.960)

def _bootstrap_ci(a: np.ndarray, level: float = 0.95, n_boot: int = 1000, rng=None):
    rng = rng or np.random.default_rng()
    n = len(a)
    if n == 0:
        return np.nan, np.nan, np.nan
    boots = rng.choice(a, size=(n_boot, n), replace=True).mean(axis=1)
    low = np.percentile(boots, (1 - level) / 2 * 100)
    high = np.percentile(boots, (1 + level) / 2 * 100)
    return a.mean(), low, high

def _hist_density(values: np.ndarray, bins="fd"):
    if len(values) == 0:
        return np.array([]), np.array([])
    density, edges = np.histogram(values, bins=bins, density=True)
    centers = 0.5 * (edges[:-1] + edges[1:])
    return centers, density

def _kde_gaussian(values: np.ndarray, grid: int = 200, bandwidth: float | None = None):
    values = np.asarray(values); n = len(values)
    if n == 0:
        return np.array([]), np.array([])
    std = values.std(ddof=1) if n > 1 else 1.0
    h = bandwidth or (std * n ** (-1 / 5))
    xs = np.linspace(values.min(), values.max(), grid)
    if not np.isfinite(h) or h <= 0: h = 1e-6
    diffs = (xs[:, None] - values[None, :]) / h
    dens = (np.exp(-0.5 * diffs**2) / np.sqrt(2*np.pi)).mean(axis=1) / h
    return xs, dens

def compute_series(
    data: pd.DataFrame | dict[str, pd.DataFrame],
    x: str,
    y: str | list[str],
    param2: str | None = None,
    stat: Dict[str, Any] | None = None,
    group: list[str] | None = None,   # extra grouping beyond x/param2 for stats
) -> pd.DataFrame:
    """
    Returns tidy DataFrame with columns: x, value, line (, lower, upper, param2, df_name)
    - stat=None: pass-through, melt metrics to long and rename x->'x'
    - stat.kind in {'mean','std_band','quantile_band','hist','kde','ecdf'}
    """
    metrics = [y] if isinstance(y, str) else list(y)
    frames = []

    def handle_df(df: pd.DataFrame, name: str | None):
        nonlocal frames
        if stat is None:
            cols = [c for c in metrics if c in df.columns]
            dims = [x] + ([param2] if param2 and param2 in df.columns else [])
            long = df[dims + cols].melt(id_vars=dims, var_name="line", value_name="value")
            long = long.rename(columns={x: "x"})
            if name: long["df_name"] = name
            frames.append(long); return

        kind = stat.get("kind", "mean").lower()
        level = float(stat.get("level", 0.95))
        ci_mode = stat.get("ci", None)  # "stderr"|"bootstrap"|None
        bins = stat.get("bins", "fd")
        bandwidth = stat.get("bandwidth", None)
        n_boot = int(stat.get("n_boot", 1000))
        quantiles = stat.get("quantiles", [0.25, 0.75])

        # choose grouping
        gcols = ["x"]; 
        if param2: gcols.append(param2)
        if group: gcols.extend([c for c in group if c not in gcols])

        if kind == "mean" or kind == "std_band":
            df2 = df.rename(columns={x: "x"})
            for m in metrics:
                pieces = []
                for keys, grp in df2.groupby(gcols, dropna=False):
                    vals = grp[m].dropna().to_numpy()
                    if len(vals) == 0:
                        row = {"x": keys[0], "value": np.nan, "lower": np.nan, "upper": np.nan, "line": m, "n": 0}
                    else:
                        mu = vals.mean()
                        if kind == "std_band":
                            sd = vals.std(ddof=1); lo, hi = mu - sd, mu + sd
                        elif ci_mode == "bootstrap":
                            mu, lo, hi = _bootstrap_ci(vals, level=level, n_boot=n_boot)
                        elif ci_mode == "stderr":
                            z = _z_for_level(level); se = vals.std(ddof=1)/np.sqrt(len(vals)) if len(vals)>1 else 0.0
                            lo, hi = mu - z*se, mu + z*se
                        else:
                            lo = hi = np.nan
                        row = {"x": keys[0], "value": mu, "lower": lo, "upper": hi, "line": m, "n": len(vals)}
                    if param2: row[param2] = keys[1]
                    pieces.append(row)
                out = pd.DataFrame(pieces)
                if name: out["df_name"] = name
                frames.append(out)

        elif kind == "quantile_band":
            df2 = df.rename(columns={x: "x"})
            qlo, qhi = float(quantiles[0]), float(quantiles[1])
            for m in metrics:
                pieces = []
                for keys, grp in df2.groupby(gcols, dropna=False):
                    vals = grp[m].dropna().to_numpy()
                    if len(vals) == 0:
                        row = {"x": keys[0], "value": np.nan, "lower": np.nan, "upper": np.nan, "line": m}
                    else:
                        med = np.median(vals); lo = np.quantile(vals, qlo); hi = np.quantile(vals, qhi)
                        row = {"x": keys[0], "value": med, "lower": lo, "upper": hi, "line": m}
                    if param2: row[param2] = keys[1]
                    pieces.append(row)
                out = pd.DataFrame(pieces)
                if name: out["df_name"] = name
                frames.append(out)

        elif kind in ("hist","pdf","kde"):
            for m in metrics:
                for p2_val, grp in (df.groupby(param2, dropna=False) if param2 else [(None, df)]):
                    vals = grp[m].dropna().to_numpy()
                    if kind == "kde":
                        xx, dens = _kde_gaussian(vals, bandwidth=bandwidth)
                    else:
                        xx, dens = _hist_density(vals, bins=bins)
                    tmp = pd.DataFrame({"x": xx, "value": dens, "line": m})
                    if param2 and p2_val is not None: tmp[param2] = p2_val
                    if name: tmp["df_name"] = name
                    frames.append(tmp)

        elif kind in ("ecdf","cdf"):
            for m in metrics:
                for p2_val, grp in (df.groupby(param2, dropna=False) if param2 else [(None, df)]):
                    vals = grp[m].dropna().to_numpy()
                    x_sorted = np.sort(vals); y = np.arange(1, len(vals)+1) / max(len(vals), 1)
                    tmp = pd.DataFrame({"x": x_sorted, "value": y, "line": m})
                    if param2 and p2_val is not None: tmp[param2] = p2_val
                    if name: tmp["df_name"] = name
                    frames.append(tmp)
        else:
            raise ValueError(f"Unknown stat.kind: {kind}")

    if isinstance(data, dict):
        for name, df in data.items():
            handle_df(df, name)
    else:
        handle_df(data, None)

    return pd.concat(frames, ignore_index=True) if frames else pd.DataFrame(columns=["x","value","line"])

