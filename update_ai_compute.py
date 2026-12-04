#!/usr/bin/env python3
"""
MacroPulse「AI 全球算力價格與產業風險監控儀表板」資料引擎 (第一階段)
產出：
  - data/ai_compute.db (永久累積 SQLite 歷史資料庫，每日自動備份至 data/backups/)
  - ai_compute_data.json (前端看板專用唯讀資料包)

嚴格遵守 Zero-Mock 與分源隔離原則：
  1. 不同資料來源與合約類型（on_demand / community_spot / marketplace_spot / cloud_on_demand）分開儲存，絕不混合平均。
  2. 多卡／整機系統（如 Azure NDv4/NDv5/NDv6 8卡或4卡）必須以已驗證的 GPU 數量換算為 USD/GPU/Hour。
  3. 尚無公開報價之型號（如 Vera Rubin、MI350）或無可靠供給數據者，誠實標示 None / N/A。
"""

import json
import os
import re
import shutil
import sqlite3
import time
from datetime import datetime, timezone, timedelta
from statistics import median

from curl_cffi import requests as curl_req

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
DATA_DIR = os.path.join(SCRIPT_DIR, "data")
BACKUP_DIR = os.path.join(DATA_DIR, "backups")
DB_PATH = os.path.join(DATA_DIR, "ai_compute.db")
OUTPUT_JSON = os.path.join(SCRIPT_DIR, "ai_compute_data.json")
TAIPEI_TZ = timezone(timedelta(hours=8))

GPU_CATALOG = [
    {"model": "NVIDIA Vera Rubin", "vendor": "NVIDIA", "arch": "Rubin", "vram_gb": 288},
    {"model": "NVIDIA B300", "vendor": "NVIDIA", "arch": "Blackwell Ultra", "vram_gb": 288},
    {"model": "NVIDIA B200", "vendor": "NVIDIA", "arch": "Blackwell", "vram_gb": 192},
    {"model": "NVIDIA GB300", "vendor": "NVIDIA", "arch": "Blackwell Ultra", "vram_gb": 288},
    {"model": "NVIDIA GB200", "vendor": "NVIDIA", "arch": "Blackwell", "vram_gb": 192},
    {"model": "NVIDIA H200", "vendor": "NVIDIA", "arch": "Hopper", "vram_gb": 141},
    {"model": "NVIDIA H100", "vendor": "NVIDIA", "arch": "Hopper", "vram_gb": 80},
    {"model": "NVIDIA A100", "vendor": "NVIDIA", "arch": "Ampere", "vram_gb": 80},
    {"model": "NVIDIA RTX PRO 6000", "vendor": "NVIDIA", "arch": "Blackwell", "vram_gb": 96},
    {"model": "AMD MI300X", "vendor": "AMD", "arch": "CDNA 3", "vram_gb": 192},
    {"model": "AMD MI325X", "vendor": "AMD", "arch": "CDNA 3", "vram_gb": 256},
    {"model": "AMD MI350系列", "vendor": "AMD", "arch": "CDNA 4", "vram_gb": 288},
]

# 已驗證之 Azure ND 系列每台 VM 對應 GPU 數量（嚴禁未確認即換算）
AZURE_SKU_MAP = {
    "Standard_ND128isr_NDR_GB200_v6": ("NVIDIA GB200", 4),
    "Standard_ND96isr_H200_v5": ("NVIDIA H200", 8),
    "Standard_ND96isr_H100_v5": ("NVIDIA H100", 8),
    "ND96isr_H100_v5": ("NVIDIA H100", 8),
    "NDamsrA100v4_Type1": ("NVIDIA A100", 8),
    "NDasrA100v4_Type1": ("NVIDIA A100", 8),
    "Standard_ND96amsr_A100_v4": ("NVIDIA A100", 8),
    "Standard_ND96isr_MI300X_v5": ("AMD MI300X", 8),
}


def init_db(conn: sqlite3.Connection) -> None:
    conn.executescript(
        """
        CREATE TABLE IF NOT EXISTS gpu_models (
            model TEXT PRIMARY KEY,
            vendor TEXT NOT NULL,
            arch TEXT,
            vram_gb INTEGER
        );
        CREATE TABLE IF NOT EXISTS gpu_prices (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            gpu_model TEXT NOT NULL,
            source TEXT NOT NULL,
            quote_date TEXT NOT NULL,
            quote_time TEXT NOT NULL,
            fetched_at TEXT NOT NULL,
            price_usd_gpu_hr REAL NOT NULL,
            currency TEXT NOT NULL DEFAULT 'USD',
            unit TEXT NOT NULL DEFAULT 'USD/GPU/Hour',
            region TEXT NOT NULL DEFAULT 'Global',
            contract_type TEXT NOT NULL,
            gpu_count INTEGER NOT NULL DEFAULT 1,
            available_gpus INTEGER,
            utilization_pct REAL,
            raw_json TEXT,
            quality_status TEXT NOT NULL DEFAULT 'valid',
            UNIQUE(gpu_model, source, quote_date, region, contract_type)
        );
        CREATE TABLE IF NOT EXISTS source_health (
            source TEXT PRIMARY KEY,
            last_attempt TEXT,
            last_success TEXT,
            status TEXT,
            records_count INTEGER DEFAULT 0,
            error_msg TEXT
        );
        CREATE TABLE IF NOT EXISTS fetch_failures (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            source TEXT NOT NULL,
            occurred_at TEXT NOT NULL,
            error_msg TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS alerts (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            alert_key TEXT UNIQUE NOT NULL,
            rule_id TEXT NOT NULL,
            severity TEXT NOT NULL,
            gpu_model TEXT,
            message TEXT NOT NULL,
            triggered_at TEXT NOT NULL,
            alert_date TEXT NOT NULL,
            acknowledged INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS alert_settings (
            key TEXT PRIMARY KEY,
            value REAL NOT NULL,
            label TEXT NOT NULL
        );
        """
    )
    default_thresholds = [
        ("b200_b300_7d_drop_pct", -10.0, "B200/B300 七日租金下跌觸發門檻 (%)"),
        ("b200_b300_30d_drop_pct", -20.0, "B200/B300 三十日租金下跌觸發門檻 (%)"),
        ("multi_market_drop_count", 2.0, "同步降價獨立市場數門檻 (個)"),
    ]
    for k, v, lbl in default_thresholds:
        conn.execute("INSERT OR IGNORE INTO alert_settings (key, value, label) VALUES (?, ?, ?)", (k, v, lbl))
    for item in GPU_CATALOG:
        conn.execute(
            "INSERT OR IGNORE INTO gpu_models (model, vendor, arch, vram_gb) VALUES (?, ?, ?, ?)",
            (item["model"], item["vendor"], item["arch"], item["vram_gb"]),
        )
    conn.commit()


def backup_db() -> None:
    os.makedirs(BACKUP_DIR, exist_ok=True)
    if not os.path.exists(DB_PATH):
        return
    today_tag = datetime.now(TAIPEI_TZ).strftime("%Y%m%d")
    dst = os.path.join(BACKUP_DIR, f"ai_compute_{today_tag}.db")
    if not os.path.exists(dst):
        shutil.copy2(DB_PATH, dst)
    backups = sorted(f for f in os.listdir(BACKUP_DIR) if f.startswith("ai_compute_") and f.endswith(".db"))
    for old in backups[:-14]:
        try:
            os.remove(os.path.join(BACKUP_DIR, old))
        except OSError:
            pass


def _request_with_retry(method: str, url: str, json_payload: dict | None = None, retries: int = 3):
    last_err = None
    for attempt in range(retries):
        try:
            if method == "POST":
                resp = curl_req.post(url, json=json_payload, timeout=18, impersonate="chrome")
            else:
                resp = curl_req.get(url, timeout=18, impersonate="chrome")
            resp.raise_for_status()
            return resp
        except Exception as exc:
            last_err = exc
            time.sleep(1.2 * (attempt + 1))
    raise last_err


def _validate_price(price: float) -> str:
    if price is None or price <= 0 or price > 50.0:
        return "anomaly"
    return "valid"


def fetch_runpod(now_iso: str, today_date: str) -> list[dict]:
    """RunPod 公開 GraphQL API（分開儲存 Secure On-Demand 與 Community Spot）。"""
    url = "https://api.runpod.io/graphql"
    query = "{ gpuTypes { id displayName memoryInGb communityPrice securePrice } }"
    resp = _request_with_retry("POST", url, {"query": query})
    gpu_types = (resp.json().get("data") or {}).get("gpuTypes") or []

    id_map = {
        "NVIDIA B300 SXM6 AC": "NVIDIA B300",
        "NVIDIA B200": "NVIDIA B200",
        "NVIDIA H200": "NVIDIA H200",
        "NVIDIA H100 80GB HBM3": "NVIDIA H100",
        "NVIDIA A100-SXM4-80GB": "NVIDIA A100",
        "NVIDIA RTX PRO 6000 Blackwell Server Edition": "NVIDIA RTX PRO 6000",
        "AMD Instinct MI300X OAM": "AMD MI300X",
    }
    rows = []
    for g in gpu_types:
        model = id_map.get(g.get("id"))
        if not model:
            continue
        sec = g.get("securePrice")
        com = g.get("communityPrice")
        if isinstance(sec, (int, float)) and sec > 0:
            rows.append({
                "gpu_model": model, "source": "RunPod (Secure)", "quote_date": today_date,
                "quote_time": now_iso, "fetched_at": now_iso, "price_usd_gpu_hr": round(float(sec), 4),
                "region": "Global", "contract_type": "on_demand", "gpu_count": 1,
                "available_gpus": None, "utilization_pct": None,
                "raw_json": json.dumps(g, ensure_ascii=False), "quality_status": _validate_price(float(sec)),
            })
        if isinstance(com, (int, float)) and com > 0:
            rows.append({
                "gpu_model": model, "source": "RunPod (Community)", "quote_date": today_date,
                "quote_time": now_iso, "fetched_at": now_iso, "price_usd_gpu_hr": round(float(com), 4),
                "region": "Global", "contract_type": "community_spot", "gpu_count": 1,
                "available_gpus": None, "utilization_pct": None,
                "raw_json": json.dumps(g, ensure_ascii=False), "quality_status": _validate_price(float(com)),
            })
    return rows


def fetch_vastai(now_iso: str, today_date: str) -> list[dict]:
    """Vast.ai 公開市場 API（計算每 GPU 單價中位數，並統計真實供給與出租率）。"""
    url = "https://console.vast.ai/api/v0/bundles/"
    resp = _request_with_retry("GET", url)
    offers = resp.json().get("offers") or []

    def _norm_vast(name: str) -> str | None:
        u = (name or "").upper()
        if "B300" in u:
            return "NVIDIA B300"
        if "B200" in u:
            return "NVIDIA B200"
        if "H200" in u:
            return "NVIDIA H200"
        if "H100" in u:
            return "NVIDIA H100"
        if "A100" in u:
            return "NVIDIA A100"
        if "RTX PRO 6000" in u:
            return "NVIDIA RTX PRO 6000"
        if "MI300X" in u:
            return "AMD MI300X"
        return None

    grouped: dict[str, dict] = {}
    for o in offers:
        model = _norm_vast(o.get("gpu_name", ""))
        ng = int(o.get("num_gpus") or 0)
        dph = o.get("dph_total")
        if not model or ng <= 0 or not isinstance(dph, (int, float)) or dph <= 0:
            continue
        per_gpu = float(dph) / ng
        bucket = grouped.setdefault(model, {"prices": [], "total_gpus": 0, "rented_gpus": 0, "avail_gpus": 0})
        bucket["prices"].append(per_gpu)
        bucket["total_gpus"] += ng
        if o.get("rented"):
            bucket["rented_gpus"] += ng
        if o.get("rentable"):
            bucket["avail_gpus"] += ng

    rows = []
    for model, b in grouped.items():
        if not b["prices"]:
            continue
        med_price = round(float(median(b["prices"])), 4)
        # Vast.ai 公開 offers 端點僅列出可租節點時 rented_gpus 為 0；僅在實際觀測到已租數時才計算出租率，否則誠實為 None
        util = round(b["rented_gpus"] / b["total_gpus"] * 100, 1) if (b["total_gpus"] > 0 and b["rented_gpus"] > 0) else None
        rows.append({
            "gpu_model": model, "source": "Vast.ai", "quote_date": today_date,
            "quote_time": now_iso, "fetched_at": now_iso, "price_usd_gpu_hr": med_price,
            "region": "Global", "contract_type": "marketplace_spot", "gpu_count": 1,
            "available_gpus": b["avail_gpus"], "utilization_pct": util,
            "raw_json": json.dumps({"sample_offers": len(b["prices"]), "total_gpus": b["total_gpus"], "rented_gpus": b["rented_gpus"]}),
            "quality_status": _validate_price(med_price),
        })
    return rows


def fetch_azure_retail(now_iso: str, today_date: str) -> list[dict]:
    """Microsoft Azure 官方 Retail Prices API（以 eastus 標準隨需價為基準並按已驗證 GPU 數換算）。"""
    url = (
        "https://prices.azure.com/api/retail/prices?"
        "$filter=serviceName%20eq%20'Virtual%20Machines'%20and%20contains(armSkuName,'ND')"
        "%20and%20priceType%20eq%20'Consumption'%20and%20armRegionName%20eq%20'eastus'&$top=100"
    )
    resp = _request_with_retry("GET", url)
    items = resp.json().get("Items") or []
    best: dict[str, dict] = {}
    for it in items:
        sku = it.get("armSkuName", "")
        if sku not in AZURE_SKU_MAP:
            continue
        prod = it.get("productName", "")
        sname = it.get("skuName", "")
        if "Windows" in prod or "Spot" in sname or "Low Priority" in sname:
            continue
        price_vm = it.get("retailPrice")
        if not isinstance(price_vm, (int, float)) or price_vm <= 0:
            continue
        model, gpu_cnt = AZURE_SKU_MAP[sku]
        per_gpu = round(float(price_vm) / gpu_cnt, 4)
        if model not in best or per_gpu < best[model]["price_usd_gpu_hr"]:
            best[model] = {
                "gpu_model": model, "source": "Azure Cloud", "quote_date": today_date,
                "quote_time": now_iso, "fetched_at": now_iso, "price_usd_gpu_hr": per_gpu,
                "region": "eastus", "contract_type": "cloud_on_demand", "gpu_count": gpu_cnt,
                "available_gpus": None, "utilization_pct": None,
                "raw_json": json.dumps({"armSkuName": sku, "vm_price": price_vm, "gpu_count": gpu_cnt}),
                "quality_status": _validate_price(per_gpu),
            }
    return list(best.values())


def fetch_lambda_pricing(now_iso: str, today_date: str) -> list[dict]:
    """Lambda Labs 公開定價頁解析（只擷取明確標示 USD/GPU/hr 之單卡價格）。"""
    resp = _request_with_retry("GET", "https://lambda.ai/pricing")
    text = re.sub(r"<[^>]+>", " ", resp.text)
    text = re.sub(r"\s+", " ", text)
    patterns = [
        ("NVIDIA B200", r"NVIDIA\s+B200[^\$]{0,80}\$(\d+\.\d{2})\s*/\s*GPU"),
        ("NVIDIA H200", r"NVIDIA\s+H200[^\$]{0,80}\$(\d+\.\d{2})\s*/\s*GPU"),
        ("NVIDIA H100", r"NVIDIA\s+H100[^\$]{0,80}\$(\d+\.\d{2})\s*/\s*GPU"),
        ("NVIDIA A100", r"NVIDIA\s+A100[^\$]{0,80}\$(\d+\.\d{2})\s*/\s*GPU"),
    ]
    rows = []
    for model, pat in patterns:
        m = re.search(pat, text, re.I)
        if m:
            val = round(float(m.group(1)), 4)
            rows.append({
                "gpu_model": model, "source": "Lambda", "quote_date": today_date,
                "quote_time": now_iso, "fetched_at": now_iso, "price_usd_gpu_hr": val,
                "region": "US", "contract_type": "cloud_on_demand", "gpu_count": 1,
                "available_gpus": None, "utilization_pct": None,
                "raw_json": json.dumps({"matched": m.group(0)[:120]}),
                "quality_status": _validate_price(val),
            })
    return rows


def save_prices(conn: sqlite3.Connection, rows: list[dict]) -> int:
    inserted = 0
    for r in rows:
        cur = conn.execute(
            """
            INSERT INTO gpu_prices (
                gpu_model, source, quote_date, quote_time, fetched_at,
                price_usd_gpu_hr, currency, unit, region, contract_type,
                gpu_count, available_gpus, utilization_pct, raw_json, quality_status
            ) VALUES (?, ?, ?, ?, ?, ?, 'USD', 'USD/GPU/Hour', ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(gpu_model, source, quote_date, region, contract_type)
            DO UPDATE SET
                quote_time = excluded.quote_time,
                fetched_at = excluded.fetched_at,
                price_usd_gpu_hr = excluded.price_usd_gpu_hr,
                available_gpus = COALESCE(excluded.available_gpus, gpu_prices.available_gpus),
                utilization_pct = COALESCE(excluded.utilization_pct, gpu_prices.utilization_pct),
                raw_json = excluded.raw_json,
                quality_status = excluded.quality_status
            """,
            (
                r["gpu_model"], r["source"], r["quote_date"], r["quote_time"], r["fetched_at"],
                r["price_usd_gpu_hr"], r["region"], r["contract_type"], r["gpu_count"],
                r["available_gpus"], r["utilization_pct"], r["raw_json"], r["quality_status"],
            ),
        )
        if cur.rowcount:
            inserted += 1
    conn.commit()
    return inserted


def _pct_change(latest: float, target: float | None) -> float | None:
    if target is None or target == 0:
        return None
    return round((latest - target) / target * 100, 2)


def _ma(vals: list[float], n: int) -> float | None:
    if len(vals) < n:
        return None
    return round(sum(vals[-n:]) / n, 3)


def export_json(conn: sqlite3.Connection, now_iso: str, today_date: str) -> dict:
    health_rows = conn.execute(
        "SELECT source, last_attempt, last_success, status, records_count, error_msg FROM source_health ORDER BY source"
    ).fetchall()
    source_health = [
        {"source": r[0], "last_attempt": r[1], "last_success": r[2], "status": r[3], "records_count": r[4], "error_msg": r[5]}
        for r in health_rows
    ]

    priority_sources = ["RunPod (Secure)", "Azure Cloud", "Lambda", "RunPod (Community)", "Vast.ai"]
    gpu_cards = []
    series_list = []

    all_series_keys = conn.execute(
        """
        SELECT DISTINCT gpu_model, source, contract_type, region
        FROM gpu_prices
        WHERE quality_status = 'valid'
        ORDER BY gpu_model, source
        """
    ).fetchall()

    series_by_model: dict[str, list[dict]] = {}
    for model, src, ctype, region in all_series_keys:
        pts = conn.execute(
            """
            SELECT quote_date, price_usd_gpu_hr, quote_time, available_gpus, utilization_pct, gpu_count
            FROM gpu_prices
            WHERE gpu_model = ? AND source = ? AND contract_type = ? AND region = ? AND quality_status = 'valid'
            ORDER BY quote_date ASC
            """,
            (model, src, ctype, region),
        ).fetchall()
        dates = [p[0] for p in pts]
        prices = [p[1] for p in pts]
        entry = {
            "id": f"{model}||{src}||{ctype}||{region}",
            "gpu_model": model,
            "source": src,
            "contract_type": ctype,
            "region": region,
            "dates": dates,
            "prices": prices,
            "latest_price": prices[-1],
            "latest_date": dates[-1],
            "quote_time": pts[-1][2],
            "available_gpus": pts[-1][3],
            "utilization_pct": pts[-1][4],
            "gpu_count": pts[-1][5],
            "observation_count": len(prices),
            "first_date": dates[0],
        }
        series_list.append(entry)
        series_by_model.setdefault(model, []).append(entry)

    for cat in GPU_CATALOG:
        m_name = cat["model"]
        candidates = series_by_model.get(m_name, [])
        primary = None
        for p_src in priority_sources:
            primary = next((c for c in candidates if c["source"] == p_src), None)
            if primary:
                break
        if not primary and candidates:
            primary = candidates[0]

        if not primary:
            gpu_cards.append({
                "gpu_model": m_name, "vendor": cat["vendor"], "arch": cat["arch"], "vram_gb": cat["vram_gb"],
                "status": "N/A", "latest_price": None, "prev_day_price": None,
                "chg_24h_pct": None, "chg_7d_pct": None, "chg_30d_pct": None,
                "chg_60d_pct": None, "chg_90d_pct": None, "chg_180d_pct": None,
                "high_52w": None, "low_52w": None, "drawdown_ath_pct": None,
                "ma7": None, "ma30": None, "ma60": None, "ma90": None,
                "source": None, "quote_time": None, "contract_type": None, "region": None,
                "available_gpus": None, "utilization_pct": None, "quotes_count": 0,
            })
            continue

        dates = primary["dates"]
        prices = primary["prices"]
        latest = prices[-1]
        yesterday = (datetime.strptime(dates[-1], "%Y-%m-%d") - timedelta(days=1)).strftime("%Y-%m-%d")
        prev_day = prices[-2] if len(prices) >= 2 and dates[-2] == yesterday else None

        def _val_days_ago(days: int) -> float | None:
            cutoff = (datetime.strptime(dates[-1], "%Y-%m-%d") - timedelta(days=days)).strftime("%Y-%m-%d")
            matches = [p for d, p in zip(dates, prices) if d <= cutoff]
            return matches[-1] if matches else None

        ath = max(prices)
        w52_cutoff = (datetime.strptime(dates[-1], "%Y-%m-%d") - timedelta(days=365)).strftime("%Y-%m-%d")
        w52_prices = [p for d, p in zip(dates, prices) if d >= w52_cutoff]

        # 供需統計取該型號 Vast.ai 真實供給（如有）
        vast_entry = next((c for c in candidates if c["source"] == "Vast.ai"), None)
        avail = vast_entry["available_gpus"] if vast_entry else primary["available_gpus"]
        util = vast_entry["utilization_pct"] if vast_entry else primary["utilization_pct"]

        gpu_cards.append({
            "gpu_model": m_name, "vendor": cat["vendor"], "arch": cat["arch"], "vram_gb": cat["vram_gb"],
            "status": "active",
            "is_stale": primary["latest_date"] != today_date,
            "latest_price": latest,
            "prev_day_price": prev_day,
            "chg_24h_pct": _pct_change(latest, prev_day),
            "chg_7d_pct": _pct_change(latest, _val_days_ago(7)),
            "chg_30d_pct": _pct_change(latest, _val_days_ago(30)),
            "chg_60d_pct": _pct_change(latest, _val_days_ago(60)),
            "chg_90d_pct": _pct_change(latest, _val_days_ago(90)),
            "chg_180d_pct": _pct_change(latest, _val_days_ago(180)),
            "high_52w": max(w52_prices) if w52_prices else None,
            "low_52w": min(w52_prices) if w52_prices else None,
            "drawdown_ath_pct": _pct_change(latest, ath),
            "ma7": _ma(prices, 7),
            "ma30": _ma(prices, 30),
            "ma60": _ma(prices, 60),
            "ma90": _ma(prices, 90),
            "source": primary["source"],
            "quote_time": primary["quote_time"],
            "contract_type": primary["contract_type"],
            "region": primary["region"],
            "available_gpus": avail,
            "utilization_pct": util,
            "quotes_count": len(candidates),
        })

    # Phase 2: 跨平台價格比較 (嚴格分離來源與合約條件)
    platform_comparison = []
    for cat in GPU_CATALOG:
        m_name = cat["model"]
        cands = series_by_model.get(m_name, [])
        if not cands:
            platform_comparison.append({"gpu_model": m_name, "quotes": [], "min_price": None, "max_price": None, "spread_pct": None})
            continue
        quotes = [{
            "source": c["source"],
            "contract_type": c["contract_type"],
            "region": c["region"],
            "price": c["latest_price"],
            "quote_date": c["latest_date"],
            "quote_time": c["quote_time"],
            "gpu_count": c["gpu_count"],
        } for c in sorted(cands, key=lambda x: x["latest_price"])]
        min_p = quotes[0]["price"]
        max_p = quotes[-1]["price"]
        spread_pct = None  # Public offers differ in configuration and purchase terms.
        platform_comparison.append({
            "gpu_model": m_name,
            "quotes": quotes,
            "min_price": min_p,
            "max_price": max_p,
            "spread_pct": spread_pct,
        })

    # Phase 2: 算力價格漲跌熱力圖 (縱軸 GPU，橫軸近 14 個觀測日)
    all_obs_dates = sorted({d for s in series_list for d in s["dates"]})[-14:]
    heatmap_rows = []
    for cat in GPU_CATALOG:
        m_name = cat["model"]
        cands = series_by_model.get(m_name, [])
        primary = None
        for p_src in priority_sources:
            primary = next((c for c in cands if c["source"] == p_src), None)
            if primary:
                break
        if not primary and cands:
            primary = cands[0]
        if not primary:
            heatmap_rows.append({"gpu_model": m_name, "cells": [{"date": dt, "pct": None, "price": None} for dt in all_obs_dates]})
            continue
        pmap = dict(zip(primary["dates"], primary["prices"]))
        sorted_p_dates = primary["dates"]
        cells = []
        for dt in all_obs_dates:
            p_cur = pmap.get(dt)
            if p_cur is None:
                cells.append({"date": dt, "pct": None, "price": None})
            else:
                idx = sorted_p_dates.index(dt)
                p_prev = pmap[sorted_p_dates[idx - 1]] if idx > 0 else None
                chg = _pct_change(p_cur, p_prev)
                cells.append({"date": dt, "pct": chg, "price": p_cur})
        heatmap_rows.append({"gpu_model": m_name, "cells": cells})

    # Phase 2: 算力供需趨勢 (誠實呈現實測可出租/出租率，無可靠資料顯示 None -> N/A)
    supply_demand = []
    for card in gpu_cards:
        m_name = card["gpu_model"]
        cands = series_by_model.get(m_name, [])
        spot_c = [c["latest_price"] for c in cands if "spot" in c["contract_type"]]
        ondem_c = [c["latest_price"] for c in cands if "demand" in c["contract_type"]]
        supply_demand.append({
            "gpu_model": m_name,
            "available_gpus": card["available_gpus"],
            "utilization_pct": card["utilization_pct"],
            "idle_gpus": None,
            "lead_time_weeks": None,
            "spot_price": min(spot_c) if spot_c else None,
            "on_demand_price": min(ondem_c) if ondem_c else None,
            "long_term_price": None,
            "secondary_market_price": None,
        })

    # Phase 2: 自動警報引擎（去重 + 讀取 SQLite 門檻）
    thresh_rows = conn.execute("SELECT key, value, label FROM alert_settings").fetchall()
    thresholds = {r[0]: r[1] for r in thresh_rows}
    t_7d = thresholds.get("b200_b300_7d_drop_pct", -10.0)
    t_30d = thresholds.get("b200_b300_30d_drop_pct", -20.0)
    t_multi = int(thresholds.get("multi_market_drop_count", 2))

    def _emit_alert(rule_id: str, severity: str, gpu_model: str, message: str):
        akey = f"{rule_id}:{gpu_model}:{today_date}"
        conn.execute(
            """
            INSERT OR IGNORE INTO alerts (alert_key, rule_id, severity, gpu_model, message, triggered_at, alert_date)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (akey, rule_id, severity, gpu_model, message, now_iso, today_date),
        )

    for card in gpu_cards:
        m = card["gpu_model"]
        if m in ("NVIDIA B200", "NVIDIA B300"):
            if card["chg_7d_pct"] is not None and card["chg_7d_pct"] <= t_7d:
                _emit_alert("b200_b300_7d_drop", "high", m, f"{m} 七日租金下跌 {card['chg_7d_pct']}%（門檻 {t_7d}%）")
            if card["chg_30d_pct"] is not None and card["chg_30d_pct"] <= t_30d:
                _emit_alert("b200_b300_30d_drop", "critical", m, f"{m} 三十日租金下跌 {card['chg_30d_pct']}%（門檻 {t_30d}%）")
        if card["latest_price"] is not None and card["ma30"] is not None and card["ma90"] is not None:
            if card["latest_price"] < card["ma30"] and card["latest_price"] < card["ma90"]:
                _emit_alert("below_ma30_ma90", "medium", m, f"{m} 最新租金 ${card['latest_price']} 跌破 MA30(${card['ma30']}) 及 MA90(${card['ma90']})")
        # 兩個以上獨立市場同步降價
        cands = series_by_model.get(m, [])
        drop_sources = [c["source"] for c in cands if len(c["prices"]) >= 2 and c["prices"][-1] < c["prices"][-2]]
        if len(set(drop_sources)) >= t_multi:
            _emit_alert("multi_market_drop", "high", m, f"{m} 在 {len(set(drop_sources))} 個獨立市場同步降價（{', '.join(sorted(set(drop_sources)))}）")
        # 出租率持續下降（最近 3 筆遞減）
        vast_entry = next((c for c in cands if c["source"] == "Vast.ai"), None)
        if vast_entry:
            u_rows = conn.execute(
                "SELECT utilization_pct FROM gpu_prices WHERE gpu_model = ? AND source = 'Vast.ai' AND utilization_pct IS NOT NULL ORDER BY quote_date DESC LIMIT 3",
                (m,),
            ).fetchall()
            if len(u_rows) == 3 and u_rows[0][0] < u_rows[1][0] < u_rows[2][0]:
                _emit_alert("util_declining", "medium", m, f"{m} Vast.ai 出租率連續 3 期下滑（最新 {u_rows[0][0]}%）")

    conn.commit()
    alert_rows = conn.execute(
        "SELECT alert_key, rule_id, severity, gpu_model, message, triggered_at, alert_date FROM alerts ORDER BY id DESC LIMIT 50"
    ).fetchall()
    alerts_list = [
        {"alert_key": r[0], "rule_id": r[1], "severity": r[2], "gpu_model": r[3], "message": r[4], "triggered_at": r[5], "alert_date": r[6]}
        for r in alert_rows
    ]

    payload = {
        "phase": 2,
        "updated_at": now_iso,
        "as_of": today_date,
        "timezone": "Asia/Taipei",
        "unit": "USD/GPU/Hour",
        "source_health": source_health,
        "gpu_cards": gpu_cards,
        "series": series_list,
        "heatmap": {"dates": all_obs_dates, "rows": heatmap_rows},
        "platform_comparison": platform_comparison,
        "supply_demand": supply_demand,
        "alerts": alerts_list,
        "alert_settings": [{"key": r[0], "value": r[1], "label": r[2]} for r in thresh_rows],
    }
    tmp = OUTPUT_JSON + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(tmp, OUTPUT_JSON)
    return payload


def main():
    print("=" * 65)
    print("MacroPulse AI Compute Price Engine (Phase 1) 啟動")
    print("=" * 65)
    os.makedirs(DATA_DIR, exist_ok=True)
    backup_db()
    conn = sqlite3.connect(DB_PATH)
    init_db(conn)

    now_tpe = datetime.now(TAIPEI_TZ)
    now_iso = now_tpe.isoformat(timespec="seconds")
    today_date = now_tpe.strftime("%Y-%m-%d")

    collectors = [
        ("RunPod", fetch_runpod),
        ("Vast.ai", fetch_vastai),
        ("Azure Cloud", fetch_azure_retail),
        ("Lambda", fetch_lambda_pricing),
    ]

    total_saved = 0
    for src_name, fn in collectors:
        try:
            rows = fn(now_iso, today_date)
            saved = save_prices(conn, rows)
            total_saved += saved
            conn.execute(
                """
                INSERT INTO source_health (source, last_attempt, last_success, status, records_count, error_msg)
                VALUES (?, ?, ?, 'ok', ?, NULL)
                ON CONFLICT(source) DO UPDATE SET
                    last_attempt = excluded.last_attempt,
                    last_success = excluded.last_success,
                    status = 'ok',
                    records_count = excluded.records_count,
                    error_msg = NULL
                """,
                (src_name, now_iso, now_iso, len(rows)),
            )
            conn.commit()
            print(f"  ✓ {src_name}: 取得 {len(rows)} 筆報價，寫入/更新 {saved} 筆")
        except Exception as exc:
            err_str = str(exc)[:300]
            conn.execute(
                """
                INSERT INTO source_health (source, last_attempt, status, error_msg)
                VALUES (?, ?, 'error', ?)
                ON CONFLICT(source) DO UPDATE SET
                    last_attempt = excluded.last_attempt,
                    status = 'error',
                    error_msg = excluded.error_msg
                """,
                (src_name, now_iso, err_str),
            )
            conn.execute(
                "INSERT INTO fetch_failures (source, occurred_at, error_msg) VALUES (?, ?, ?)",
                (src_name, now_iso, err_str),
            )
            conn.commit()
            print(f"  ✗ {src_name} 失敗: {err_str}")

    payload = export_json(conn, now_iso, today_date)
    conn.close()
    active_cnt = sum(1 for c in payload["gpu_cards"] if c["status"] == "active")
    print(f"🎉 已完成 Phase 1 匯出: {OUTPUT_JSON}")
    print(f"  • 涵蓋 GPU 型號: {active_cnt}/{len(payload['gpu_cards'])} 檔有公開報價 | 總序列數: {len(payload['series'])}")


if __name__ == "__main__":
    main()
