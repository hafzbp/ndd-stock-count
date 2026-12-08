"""Builds assets/test/practice-sales-report.xlsx (dummy, same layout as SAP's "Report Document Sales Malaysia")
from practice_sales.json written by seed.mjs. Upload it in the TEST environment to practise sales report -> GIO.
After "Reset test data" the same file can be uploaded again.   python3 tools/test-env/practice_xlsx.py"""
import json, datetime, os, openpyxl
from openpyxl.styles import Font
HERE = os.path.dirname(os.path.abspath(__file__))
rows = json.load(open(os.path.join(HERE, "practice_sales.json")))
desc = json.load(open(os.path.join(HERE, "sku_desc.json")))
H = ['#', 'Item Code', 'Description.', 'Billing Type', 'Cancel Bill. Doc.', 'Customer/Vendor Code', 'Customer/Vendor Name', 'Region', 'Distribution Channel', 'Customer Group',
     'Billing Number', 'Delivery Number', 'Sales Order Number', 'Customer Reference', 'Ship to', 'BP Referance No', 'Posting Date', 'Accounting Doc.', 'Branch Name', 'Product hierarchy',
     'Quantity', 'UoM Code', 'CTN Qty', 'UoM', 'Price Bef Discount', 'Price', 'Disc. % for Document', 'Gross Total', 'Discount Total', 'Sales', 'Vat', 'Net Amount',
     'Salesman ID', 'Salesman Name', 'Sales Group', 'Sales Office', 'Storage Location', 'Reason Code']
lines = sum(len(r["lines"]) for r in rows)
wb = openpyxl.Workbook(); ws = wb.active; ws.title = "Sheet1"
ws.append(["Report Document Sales Malaysia"]); ws["A1"].font = Font(bold=True, size=13)
ws.append([f"Total No. of Records Selected:      {lines}"]); ws.append([]); ws.append(H)
for c in ws[4]: c.font = Font(bold=True)
n = 0
for r in rows:
    day = datetime.datetime.strptime(r["date"], "%Y-%m-%d")
    deliv = str(8000000000 + int(r["doc"]) % 1000000); so = str(1100000000 + int(r["doc"]) % 1000000)
    for l in r["lines"]:
        n += 1; price = 12.5 if l["uom"] == "KAR" else 1.8 if l["uom"] == "BOX" else 0.4
        q = l["qty"]; amt = round(q * price, 2)
        ws.append([str(n), l["code"], desc.get(l["code"], "SKU " + l["code"]), r["billType"], "", r["custCode"], r["custName"], "Central" if "Shah" in r["branch"] else "Southern",
                   r.get("channel", "SPS"), "Retail", r["doc"], deliv, so, "", r["custCode"], "", day, "", r["branch"], "",
                   float(q), l["uom"], float(l.get("ctnQty") or 0) * (-1 if q < 0 else 1), l["uom"], price, price, 0.0, amt, 0.0, amt, 0.0, amt,
                   "S" + r["custCode"][-3:], "Salesman (dummy)", "G01", "O01", l.get("sloc", "MW00"), r.get("reason", "")])
for row in ws.iter_rows(min_row=5, min_col=17, max_col=17):
    for c in row: c.number_format = "dd.mm.yyyy"
out = os.path.join(HERE, "..", "..", "assets", "test", "practice-sales-report.xlsx")
os.makedirs(os.path.dirname(out), exist_ok=True); wb.save(out)
print("written", out, len(rows), "documents,", lines, "lines")
