#!/usr/bin/env python3
import argparse
import json
import re
import sys
import time
from dataclasses import dataclass, asdict
from typing import Dict, Iterable, List, Optional, Tuple
from urllib.parse import urlencode

import requests

USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/120.0 Safari/537.36"
)

EU_COUNTRIES = {
    "AT", "BE", "BG", "HR", "CY", "CZ", "DK", "EE", "FI", "FR",
    "DE", "GR", "HU", "IE", "IT", "LT", "LU", "LV", "MT", "NL",
    "PL", "PT", "RO", "SE", "SI", "SK", "ES",
}

ACCIDENT_FREE_POSITIVE = [
    "bezwypadkowy",
    "bez wypadku",
    "accident free",
    "no accident",
    "unfallfrei",
]

ACCIDENT_FREE_NEGATIVE = [
    "damaged",
    "uszkodzony",
    "accident",
    "crash",
]


@dataclass
class Listing:
    source: str
    country: str
    title: str
    year: Optional[int]
    mileage_km: Optional[int]
    price: Optional[float]
    currency: Optional[str]
    price_pln: Optional[float]
    total_pln: Optional[float]
    url: str
    accident_free: Optional[bool]
    keywords_match: bool
    notes: str


class FxRates:
    def __init__(self, session: requests.Session, manual_rates: Dict[str, float]):
        self.session = session
        self.rates = {k.upper(): v for k, v in manual_rates.items()}

    def get_pln_rate(self, currency: str) -> Optional[float]:
        currency = currency.upper()
        if currency == "PLN":
            return 1.0
        if currency in self.rates:
            return self.rates[currency]
        rate = fetch_nbp_rate(self.session, currency)
        if rate:
            self.rates[currency] = rate
        return rate


def fetch_nbp_rate(session: requests.Session, currency: str) -> Optional[float]:
    url = f"https://api.nbp.pl/api/exchangerates/rates/A/{currency}/?format=json"
    try:
        resp = session.get(url, timeout=15)
        resp.raise_for_status()
        data = resp.json()
        return float(data["rates"][0]["mid"])
    except Exception as exc:
        print(f"warn: failed to fetch NBP rate for {currency}: {exc}", file=sys.stderr)
        return None


def parse_int(value: Optional[str]) -> Optional[int]:
    if value is None:
        return None
    if isinstance(value, (int, float)):
        return int(value)
    digits = re.sub(r"[^0-9]", "", str(value))
    return int(digits) if digits else None


def parse_year(value: Optional[str]) -> Optional[int]:
    if not value:
        return None
    match = re.search(r"(19\d{2}|20\d{2})", str(value))
    return int(match.group(1)) if match else None


def normalize_text(text: str) -> str:
    return (text or "").lower()


def infer_accident_free(text: str) -> Optional[bool]:
    text_norm = normalize_text(text)
    if any(key in text_norm for key in ACCIDENT_FREE_POSITIVE):
        return True
    if any(key in text_norm for key in ACCIDENT_FREE_NEGATIVE):
        return False
    return None


def extract_next_data(html: str) -> Optional[dict]:
    match = re.search(
        r'<script id="__NEXT_DATA__" type="application/json"[^>]*>(.*?)</script>',
        html,
        re.S,
    )
    if not match:
        return None
    try:
        return json.loads(match.group(1))
    except json.JSONDecodeError:
        return None


def build_otomoto_url(min_year: int, max_mileage_km: int, page: int) -> str:
    params = {
        "search[filter_float_year:from]": str(min_year),
        "search[filter_float_mileage:to]": str(max_mileage_km),
    }
    if page > 1:
        params["page"] = str(page)
    return "https://www.otomoto.pl/osobowe/jeep/grand-cherokee?" + urlencode(params)


def parse_otomoto_listings(html: str) -> List[dict]:
    data = extract_next_data(html)
    if not data:
        return []
    urql_state = data.get("props", {}).get("pageProps", {}).get("urqlState", {})
    edges: List[dict] = []
    for entry in urql_state.values():
        data_str = entry.get("data") if isinstance(entry, dict) else None
        if not data_str or "advertSearch" not in data_str:
            continue
        try:
            payload = json.loads(data_str)
        except json.JSONDecodeError:
            continue
        search = payload.get("advertSearch")
        if search and search.get("edges"):
            edges = search["edges"]
            break
    listings = []
    for edge in edges:
        node = edge.get("node", {})
        if not node:
            continue
        params = {p.get("key"): p.get("value") or p.get("displayValue") for p in node.get("parameters", [])}
        price_obj = node.get("price", {}).get("amount", {})
        listings.append(
            {
                "source": "otomoto",
                "country": "PL",
                "title": node.get("title") or "",
                "short_desc": node.get("shortDescription") or "",
                "version": params.get("version") or "",
                "year": parse_int(params.get("year")),
                "mileage_km": parse_int(params.get("mileage")),
                "price": parse_int(price_obj.get("value")),
                "currency": price_obj.get("currencyCode") or "PLN",
                "url": node.get("url") or "",
                "location": " ".join(
                    [
                        (node.get("location", {}).get("city", {}) or {}).get("name", ""),
                        (node.get("location", {}).get("region", {}) or {}).get("name", ""),
                    ]
                ).strip(),
            }
        )
    return listings


def build_autoscout_url(
    country_code: str,
    min_year: int,
    max_mileage_km: int,
    page: int,
    size: int,
) -> str:
    params = {
        "sort": "standard",
        "desc": "0",
        "ustate": "N,U",
        "size": str(size),
        "page": str(page),
        "cy": country_code,
        "fregfrom": str(min_year),
        "kmto": str(max_mileage_km),
        "atype": "C",
    }
    return "https://www.autoscout24.com/lst/jeep/grand-cherokee?" + urlencode(params)


def parse_autoscout_listings(html: str) -> Tuple[List[dict], Optional[int]]:
    data = extract_next_data(html)
    if not data:
        return [], None
    page_props = data.get("props", {}).get("pageProps", {})
    listings_raw = page_props.get("listings", [])
    number_of_pages = page_props.get("numberOfPages")
    listings = []
    for item in listings_raw:
        vehicle = item.get("vehicle", {})
        tracking = item.get("tracking", {})
        title = " ".join(
            [
                vehicle.get("make") or "",
                vehicle.get("model") or "",
                vehicle.get("modelVersionInput") or "",
            ]
        ).strip()
        mileage_km = parse_int(tracking.get("mileage")) or parse_int(vehicle.get("mileageInKm"))
        year = parse_year(tracking.get("firstRegistration"))
        price_val = parse_int(tracking.get("price"))
        listings.append(
            {
                "source": "autoscout24",
                "country": (item.get("location", {}) or {}).get("countryCode", ""),
                "title": title,
                "short_desc": vehicle.get("modelVersionInput") or "",
                "version": vehicle.get("variant") or "",
                "year": year,
                "mileage_km": mileage_km,
                "price": price_val,
                "currency": "EUR",
                "url": "https://www.autoscout24.com" + (item.get("url") or ""),
                "location": " ".join(
                    [
                        (item.get("location", {}) or {}).get("city", ""),
                        (item.get("location", {}) or {}).get("countryCode", ""),
                    ]
                ).strip(),
                "notes": (item.get("price", {}) or {}).get("priceFormatted", "") or "",
            }
        )
    return listings, number_of_pages


def format_amount(value: Optional[float]) -> str:
    if value is None:
        return ""
    return f"{int(round(value)):,}"


def compute_excise_rate(engine_cc: int, override_rate: Optional[float]) -> float:
    if override_rate is not None:
        return override_rate
    return 0.186 if engine_cc > 2000 else 0.031


def compute_total_pln(
    price_pln: float,
    country_code: str,
    excise_rate: float,
    duty_rate: float,
    vat_rate: float,
    fixed_fees_pln: float,
    pl_add_excise: bool,
) -> float:
    if country_code == "PL" and not pl_add_excise:
        return price_pln + fixed_fees_pln
    if country_code in EU_COUNTRIES:
        excise = price_pln * excise_rate
        return price_pln + excise + fixed_fees_pln
    duty = price_pln * duty_rate
    vat = (price_pln + duty) * vat_rate
    excise = price_pln * excise_rate
    return price_pln + duty + vat + excise + fixed_fees_pln


def build_listing(
    raw: dict,
    fx: FxRates,
    keywords: List[str],
    excise_rate: float,
    duty_rate: float,
    vat_rate: float,
    fixed_fees_pln: float,
    pl_add_excise: bool,
) -> Optional[Listing]:
    currency = (raw.get("currency") or "").upper()
    price = raw.get("price")
    if price in (None, 0):
        return None
    rate = fx.get_pln_rate(currency)
    if rate is None:
        return None
    price_pln = price * rate
    total_pln = compute_total_pln(
        price_pln,
        (raw.get("country") or "").upper(),
        excise_rate,
        duty_rate,
        vat_rate,
        fixed_fees_pln,
        pl_add_excise,
    )
    text_for_keywords = " ".join(
        [
            raw.get("title") or "",
            raw.get("short_desc") or "",
            raw.get("version") or "",
        ]
    )
    keywords_match = True if not keywords else any(k in normalize_text(text_for_keywords) for k in keywords)
    accident_free = infer_accident_free(text_for_keywords)
    return Listing(
        source=raw.get("source") or "",
        country=(raw.get("country") or "").upper(),
        title=raw.get("title") or "",
        year=raw.get("year"),
        mileage_km=raw.get("mileage_km"),
        price=price,
        currency=currency,
        price_pln=price_pln,
        total_pln=total_pln,
        url=raw.get("url") or "",
        accident_free=accident_free,
        keywords_match=keywords_match,
        notes=raw.get("notes") or "",
    )


def filter_listing(listing: Listing, args: argparse.Namespace) -> bool:
    if listing.year is None or listing.year < args.min_year:
        return False
    if listing.mileage_km is None or listing.mileage_km > args.max_mileage_km:
        return False
    if listing.total_pln is None or listing.total_pln > args.max_total_pln:
        return False
    if args.require_keywords and not listing.keywords_match:
        return False
    if args.require_accident_free and listing.accident_free is not True:
        return False
    return True


def print_table(listings: List[Listing]) -> None:
    headers = ["TOTAL_PLN", "PRICE_PLN", "YEAR", "KM", "CN", "ACC", "TITLE", "URL"]
    rows = []
    for item in listings:
        acc = "?"
        if item.accident_free is True:
            acc = "yes"
        elif item.accident_free is False:
            acc = "no"
        rows.append(
            [
                format_amount(item.total_pln),
                format_amount(item.price_pln),
                str(item.year or ""),
                format_amount(item.mileage_km),
                item.country,
                acc,
                item.title,
                item.url,
            ]
        )
    widths = [len(h) for h in headers]
    for row in rows:
        widths = [max(w, len(str(cell))) for w, cell in zip(widths, row)]
    header_line = " | ".join(h.ljust(w) for h, w in zip(headers, widths))
    sep_line = "-+-".join("-" * w for w in widths)
    print(header_line)
    print(sep_line)
    for row in rows:
        print(" | ".join(str(cell).ljust(w) for cell, w in zip(row, widths)))


def parse_manual_fx(values: Optional[List[str]]) -> Dict[str, float]:
    rates: Dict[str, float] = {}
    if not values:
        return rates
    for item in values:
        if "=" not in item:
            continue
        code, val = item.split("=", 1)
        try:
            rates[code.strip().upper()] = float(val.strip())
        except ValueError:
            pass
    return rates


def get_session() -> requests.Session:
    session = requests.Session()
    session.headers.update({"User-Agent": USER_AGENT})
    return session


def fetch_html(session: requests.Session, url: str) -> str:
    resp = session.get(url, timeout=30)
    resp.raise_for_status()
    return resp.text


def main() -> int:
    parser = argparse.ArgumentParser(description="Search Jeep Grand Cherokee SRT listings.")
    parser.add_argument("--min-year", type=int, default=2017)
    parser.add_argument("--max-mileage-km", type=int, default=70000)
    parser.add_argument("--max-total-pln", type=int, default=200000)
    parser.add_argument("--keywords", default="SRT,SRT8")
    parser.add_argument("--ignore-keywords", action="store_true")
    parser.add_argument("--require-accident-free", action="store_true")
    parser.add_argument("--pages", type=int, default=1)
    parser.add_argument("--delay", type=float, default=1.0)
    parser.add_argument("--sources", default="otomoto,autoscout24")
    parser.add_argument("--autoscout-countries", default="DE,AT")
    parser.add_argument("--autoscout-page-size", type=int, default=20)
    parser.add_argument("--engine-cc", type=int, default=6400)
    parser.add_argument("--excise-rate", type=float, default=None)
    parser.add_argument("--duty-rate", type=float, default=0.10)
    parser.add_argument("--vat-rate", type=float, default=0.23)
    parser.add_argument("--fixed-fees-pln", type=float, default=0.0)
    parser.add_argument("--pl-add-excise", action="store_true")
    parser.add_argument("--fx", action="append", help="Manual FX rate, e.g. EUR=4.35")
    parser.add_argument("--format", choices=["table", "json", "csv"], default="table")
    parser.add_argument("--out", help="Write output to file")
    args = parser.parse_args()

    keywords = [k.strip().lower() for k in args.keywords.split(",") if k.strip()]
    require_keywords = bool(keywords) and not args.ignore_keywords
    args.require_keywords = require_keywords

    manual_fx = parse_manual_fx(args.fx)
    excise_rate = compute_excise_rate(args.engine_cc, args.excise_rate)

    session = get_session()
    fx = FxRates(session, manual_fx)

    all_listings: List[Listing] = []
    sources = [s.strip().lower() for s in args.sources.split(",") if s.strip()]

    if "otomoto" in sources:
        for page in range(1, args.pages + 1):
            url = build_otomoto_url(args.min_year, args.max_mileage_km, page)
            try:
                html = fetch_html(session, url)
            except Exception as exc:
                print(f"warn: otomoto page {page} failed: {exc}", file=sys.stderr)
                continue
            for raw in parse_otomoto_listings(html):
                listing = build_listing(
                    raw,
                    fx,
                    keywords,
                    excise_rate,
                    args.duty_rate,
                    args.vat_rate,
                    args.fixed_fees_pln,
                    args.pl_add_excise,
                )
                if listing:
                    all_listings.append(listing)
            if page < args.pages:
                time.sleep(args.delay)

    if "autoscout24" in sources:
        countries = [c.strip().upper() for c in args.autoscout_countries.split(",") if c.strip()]
        for country in countries:
            max_pages = args.pages
            for page in range(1, max_pages + 1):
                url = build_autoscout_url(
                    country,
                    args.min_year,
                    args.max_mileage_km,
                    page,
                    args.autoscout_page_size,
                )
                try:
                    html = fetch_html(session, url)
                except Exception as exc:
                    print(f"warn: autoscout24 {country} page {page} failed: {exc}", file=sys.stderr)
                    break
                raw_listings, total_pages = parse_autoscout_listings(html)
                if total_pages:
                    max_pages = min(max_pages, int(total_pages))
                for raw in raw_listings:
                    listing = build_listing(
                        raw,
                        fx,
                        keywords,
                        excise_rate,
                        args.duty_rate,
                        args.vat_rate,
                        args.fixed_fees_pln,
                        args.pl_add_excise,
                    )
                    if listing:
                        all_listings.append(listing)
                if page < max_pages:
                    time.sleep(args.delay)

    filtered = [item for item in all_listings if filter_listing(item, args)]
    filtered.sort(key=lambda x: (x.total_pln or 0, x.year or 0))

    if args.format == "table":
        print_table(filtered)
        return 0

    output_rows = [asdict(item) for item in filtered]
    if args.format == "json":
        content = json.dumps(output_rows, indent=2)
    else:
        headers = list(output_rows[0].keys()) if output_rows else []
        lines = [",".join(headers)] if headers else []
        for row in output_rows:
            lines.append(",".join(str(row.get(h, "")) for h in headers))
        content = "\n".join(lines)

    if args.out:
        with open(args.out, "w", encoding="utf-8") as handle:
            handle.write(content)
    else:
        print(content)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
