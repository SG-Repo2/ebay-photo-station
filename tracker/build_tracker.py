#!/usr/bin/env python3
"""Build/refresh art-house-tracker.xlsx from intake sessions.

Sheets: Dashboard | Inventory | Comps | Listings | Sales
Sync rule: rows keyed by session_id. Machine columns refresh from
manifest/identification/pricing/draft/published JSON; manual columns
(cost, bin_location, notes, sold fields) are preserved across rebuilds.
Requires: pip install openpyxl
"""
import json
from pathlib import Path
from openpyxl import Workbook, load_workbook
from openpyxl.styles import Font, PatternFill
from openpyxl.utils import get_column_letter
from openpyxl.worksheet.datavalidation import DataValidation

ROOT = Path(__file__).resolve().parent.parent
INTAKE = ROOT / "intake"
OUT = ROOT / "tracker" / "art-house-tracker.xlsx"

INV_COLS = ["session_id", "sku", "tier", "lot_id", "flag_review", "flag_reason",
            "est_value_usd", "item_type", "title", "player_or_film",
            "year", "set_or_edition", "card_number", "parallel_or_variant",
            "serial", "graded", "condition", "status", "bin_location",
            "cost_usd", "bin_price_usd", "offer_floor_usd", "ebay_item_id",
            "listing_url", "listed_date", "sold_date", "sold_price_usd",
            "fees_usd", "shipping_cost_usd", "net_usd", "notes"]
MANUAL = {"sku", "bin_location", "cost_usd", "sold_date", "sold_price_usd",
          "fees_usd", "shipping_cost_usd", "notes"}
COMP_COLS = ["session_id", "title", "comp_price_usd", "comp_date",
             "match", "url", "notes"]
STATUSES = "capturing,awaiting_muse,identified,comped,priced,drafted,qa_pass," \
           "awaiting_approval,listed,sold,shipped,returned,hold,pc_keep"

def load_json(p):
    return json.loads(p.read_text()) if p.exists() else {}

def session_rows():
    rows, comps = [], []
    if not INTAKE.exists():
        return rows, comps
    for d in sorted(INTAKE.iterdir()):
        if not (d / "manifest.json").exists():
            continue
        m = load_json(d / "manifest.json")
        ident = load_json(d / "identification.json")
        a = ident.get("attributes", {})
        pricing = load_json(d / "pricing.json")
        draft = load_json(d / "draft.json")
        pub = load_json(d / "published.json")
        lot = load_json(d / "lot.json")
        flagged = [i for i in lot.get("items", []) if i.get("flag_review")]
        rows.append({
            "session_id": m["id"], "item_type": m.get("item_type", ""),
            "tier": m.get("tier", 0 if m.get("item_type", "").startswith("lot") else ""),
            "lot_id": m["id"] if lot else "",
            "flag_review": "YES" if flagged else "",
            "flag_reason": "; ".join(
                f"{i.get('description','?')} ~${i.get('est_value_usd','?')}: {i.get('flag_reason','')}"
                for i in flagged),
            "est_value_usd": lot.get("lot_est_total_usd", ""),
            "title": draft.get("title") or ident.get("title_seed", ""),
            "player_or_film": a.get("player") or a.get("film", ""),
            "year": a.get("year", ""), "set_or_edition": a.get("set") or a.get("edition", ""),
            "card_number": a.get("card_number", ""),
            "parallel_or_variant": a.get("parallel") or a.get("variant", ""),
            "serial": a.get("serial_number") or "",
            "graded": (f"{a['graded']['company']} {a['graded']['grade']}"
                       if a.get("graded") else "raw" if m.get("item_type") == "baseball_card" else ""),
            "condition": draft.get("condition", ""),
            "status": pub.get("status") or m["status"],
            "bin_price_usd": pricing.get("bin_usd") or draft.get("price_usd", ""),
            "offer_floor_usd": pricing.get("offer_floor_usd", ""),
            "ebay_item_id": pub.get("ebay_item_id", ""),
            "listing_url": pub.get("listing_url", ""),
            "listed_date": pub.get("listed_date", ""),
        })
        for c in load_json(d / "comps.json").get("comps", []):
            comps.append({"session_id": m["id"], "title": ident.get("title_seed", ""),
                          "comp_price_usd": c.get("price", ""), "comp_date": c.get("date", ""),
                          "match": c.get("match", ""), "url": c.get("url", ""),
                          "notes": c.get("notes", "")})
    return rows, comps

def style_header(ws, ncols):
    fill = PatternFill("solid", fgColor="1F3864")
    for col in range(1, ncols + 1):
        c = ws.cell(row=1, column=col)
        c.font = Font(bold=True, color="FFFFFF"); c.fill = fill
        ws.column_dimensions[get_column_letter(col)].width = 16
    ws.freeze_panes = "A2"
    ws.auto_filter.ref = f"A1:{get_column_letter(ncols)}1"

def main():
    rows, comps = session_rows()
    # preserve manual columns from existing workbook
    manual = {}
    if OUT.exists():
        old = load_workbook(OUT)
        if "Inventory" in old.sheetnames:
            ws = old["Inventory"]
            hdr = [c.value for c in ws[1]]
            for r in ws.iter_rows(min_row=2, values_only=True):
                rec = dict(zip(hdr, r))
                if rec.get("session_id"):
                    manual[rec["session_id"]] = {k: rec.get(k) for k in MANUAL}
    wb = Workbook()

    dash = wb.active; dash.title = "Dashboard"
    dash["A1"] = "Art House Archive — tracker"; dash["A1"].font = Font(bold=True, size=14)
    inv_last = max(len(rows) + 1, 2)
    col = {name: get_column_letter(i + 1) for i, name in enumerate(INV_COLS)}
    dash_rows = [
        ("Items tracked", f"=COUNTA(Inventory!A2:A{inv_last})"),
        ("Currently listed", f'=COUNTIF(Inventory!{col["status"]}2:{col["status"]}{inv_last},"listed")'),
        ("Awaiting approval", f'=COUNTIF(Inventory!{col["status"]}2:{col["status"]}{inv_last},"awaiting_approval")'),
        ("Sold", f'=COUNTIF(Inventory!{col["status"]}2:{col["status"]}{inv_last},"sold")'),
        ("Gross sold $", f"=SUM(Inventory!{col['sold_price_usd']}2:{col['sold_price_usd']}{inv_last})"),
        ("Net profit $ (net - cost)", f"=SUM(Inventory!{col['net_usd']}2:{col['net_usd']}{inv_last})-SUM(Inventory!{col['cost_usd']}2:{col['cost_usd']}{inv_last})"),
        ("Listed inventory value $", f'=SUMIF(Inventory!{col["status"]}2:{col["status"]}{inv_last},"listed",Inventory!{col["bin_price_usd"]}2:{col["bin_price_usd"]}{inv_last})'),
    ]
    for i, (label, formula) in enumerate(dash_rows, start=3):
        dash.cell(row=i, column=1, value=label).font = Font(bold=True)
        dash.cell(row=i, column=2, value=formula)
    dash.column_dimensions["A"].width = 32; dash.column_dimensions["B"].width = 18

    ws = wb.create_sheet("Inventory")
    ws.append(INV_COLS); style_header(ws, len(INV_COLS))
    for r in rows:
        r.update({k: v for k, v in manual.get(r["session_id"], {}).items() if v not in (None, "")})
        ws.append([r.get(c, "") for c in INV_COLS])
        row = ws.max_row
        # net = sold - fees - shipping (only when sold price present)
        ws.cell(row=row, column=INV_COLS.index("net_usd") + 1,
                value=f'=IF({col["sold_price_usd"]}{row}="","",'
                      f'{col["sold_price_usd"]}{row}-{col["fees_usd"]}{row}-{col["shipping_cost_usd"]}{row})')
    dv = DataValidation(type="list", formula1=f'"{STATUSES}"', allow_blank=True)
    ws.add_data_validation(dv)
    dv.add(f'{col["status"]}2:{col["status"]}{inv_last + 50}')

    ws = wb.create_sheet("Comps")
    ws.append(COMP_COLS); style_header(ws, len(COMP_COLS))
    for c in comps:
        ws.append([c.get(k, "") for k in COMP_COLS])

    ws = wb.create_sheet("Review Queue")
    rq_cols = ["lot_session_id", "position", "description", "est_value_usd",
               "flag_reason", "sean_decision", "new_session_id"]
    ws.append(rq_cols); style_header(ws, len(rq_cols))
    if INTAKE.exists():
        for d in sorted(INTAKE.iterdir()):
            lot = load_json(d / "lot.json")
            for i in lot.get("items", []):
                if i.get("flag_review"):
                    ws.append([d.name, i.get("position", ""), i.get("description", ""),
                               i.get("est_value_usd", ""), i.get("flag_reason", ""), "", ""])

    for name in ("Listings", "Sales"):
        ws = wb.create_sheet(name)
        ws.append(INV_COLS); style_header(ws, len(INV_COLS))
        want = "listed" if name == "Listings" else "sold"
        for i in range(2, inv_last + 1):
            ws.cell(row=i, column=1,
                    value=f'=IF(Inventory!{col["status"]}{i}="{want}",Inventory!A{i},"")')
        ws.cell(row=1, column=1).value = "session_id (auto from Inventory status)"

    OUT.parent.mkdir(exist_ok=True)
    wb.save(OUT)
    print(f"wrote {OUT}  inventory={len(rows)} comps={len(comps)}")

if __name__ == "__main__":
    main()
