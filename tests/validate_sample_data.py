"""Validate the sample data for the Snowflake retail data warehouse.

Standard library only. Run from the repository root:

    python3 tests/validate_sample_data.py

Checks the four CSVs in data/:
  * row counts: 8 customers, 8 products, 4 stores, 20 sales lines
  * grain: one row per (sale_id, product_code) in sample_sales.csv
  * referential integrity: every sale references a known customer,
    product, and store code from the dimension CSVs
  * no null keys: sale_id, customer_code, product_code, store_code,
    sale_date are present on every sales row
  * no negative quantity or unit price; quantity is a positive integer
  * discount_pct is between 0 and 1 inclusive
  * sale_date parses as a date and falls in the sample window
    (January–February 2026)
  * total revenue = quantity * unit_price * (1 - discount_pct) sums to
    $8,052.50

Prints PASS/FAIL per check and exits non-zero if any check fails.
This validates the sample data only. The Snowflake SQL in sql/ was not
executed against a live warehouse and is not exercised here.
"""

import csv
import sys
from datetime import date
from decimal import Decimal
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DATA = ROOT / "data"

EXPECTED = {
    "customers": 8,
    "products": 8,
    "stores": 4,
    "sales": 20,
}
EXPECTED_REVENUE = Decimal("8052.50")
SAMPLE_START = date(2026, 1, 1)
SAMPLE_END = date(2026, 2, 28)

results = []


def check(name, passed, detail=""):
    results.append((name, passed, detail))
    status = "PASS" if passed else "FAIL"
    line = f"[{status}] {name}"
    if detail:
        line += f" — {detail}"
    print(line)


def read_csv(filename):
    path = DATA / filename
    with open(path, newline="", encoding="utf-8") as f:
        return list(csv.DictReader(f))


def main():
    customers = read_csv("sample_customers.csv")
    products = read_csv("sample_products.csv")
    stores = read_csv("sample_stores.csv")
    sales = read_csv("sample_sales.csv")

    # Row counts
    check("customers row count", len(customers) == EXPECTED["customers"],
          f"expected {EXPECTED['customers']}, got {len(customers)}")
    check("products row count", len(products) == EXPECTED["products"],
          f"expected {EXPECTED['products']}, got {len(products)}")
    check("stores row count", len(stores) == EXPECTED["stores"],
          f"expected {EXPECTED['stores']}, got {len(stores)}")
    check("sales row count", len(sales) == EXPECTED["sales"],
          f"expected {EXPECTED['sales']}, got {len(sales)}")

    # No null keys
    key_fields = ["sale_id", "sale_date", "customer_code",
                  "product_code", "store_code"]
    null_keys = [r["sale_id"] for r in sales
                 if any(not (r.get(f) or "").strip() for f in key_fields)]
    check("no null keys in sales", not null_keys,
          f"{len(null_keys)} row(s) with a missing key" if null_keys else "all keys present")

    # Grain: one row per (sale_id, product_code)
    seen = set()
    duplicates = []
    for r in sales:
        grain = (r["sale_id"], r["product_code"])
        if grain in seen:
            duplicates.append(grain)
        seen.add(grain)
    check("grain: one row per (sale_id, product_code)", not duplicates,
          f"duplicate grain keys: {duplicates}" if duplicates else "no duplicates")

    # Referential integrity against the dimension CSVs
    customer_codes = {r["customer_code"] for r in customers}
    product_codes = {r["product_code"] for r in products}
    store_codes = {r["store_code"] for r in stores}
    unknown = [r["sale_id"] for r in sales
               if r["customer_code"] not in customer_codes
               or r["product_code"] not in product_codes
               or r["store_code"] not in store_codes]
    check("sales reference known customer/product/store codes", not unknown,
          f"unknown references in sales: {unknown}" if unknown else "all references resolve")

    # Quantity and price: positive, quantity an integer
    bad_qty_price = []
    for r in sales:
        try:
            qty = int(r["quantity"])
            price = Decimal(r["unit_price"])
            if qty <= 0 or price <= 0:
                bad_qty_price.append(r["sale_id"])
        except (ValueError, ArithmeticError):
            bad_qty_price.append(r["sale_id"])
    check("quantity and unit price are positive", not bad_qty_price,
          f"rows failing: {bad_qty_price}" if bad_qty_price else "all positive")

    # Discount between 0 and 1 inclusive
    bad_discount = []
    for r in sales:
        try:
            d = Decimal(r["discount_pct"])
            if d < 0 or d > 1:
                bad_discount.append(r["sale_id"])
        except (ValueError, ArithmeticError):
            bad_discount.append(r["sale_id"])
    check("discount_pct between 0 and 1", not bad_discount,
          f"rows failing: {bad_discount}" if bad_discount else "all in range")

    # Sale dates parse and fall in Jan–Feb 2026
    bad_dates = []
    for r in sales:
        try:
            year, month, day = (int(x) for x in r["sale_date"].split("-"))
            d = date(year, month, day)
            if not (SAMPLE_START <= d <= SAMPLE_END):
                bad_dates.append(r["sale_id"])
        except (ValueError, TypeError):
            bad_dates.append(r["sale_id"])
    check("sale dates in Jan–Feb 2026", not bad_dates,
          f"rows failing: {bad_dates}" if bad_dates else "all in window")

    # Total revenue
    total = sum(
        (Decimal(r["quantity"]) * Decimal(r["unit_price"])
         * (Decimal("1") - Decimal(r["discount_pct"])))
        for r in sales
    )
    total = total.quantize(Decimal("0.01"))
    check("total revenue is $8,052.50", total == EXPECTED_REVENUE,
          f"computed ${total}")

    failed = [name for name, passed, _ in results if not passed]
    print()
    if failed:
        print(f"FAILED: {len(failed)} of {len(results)} checks failed.")
        return 1
    print(f"PASSED: all {len(results)} checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
