# v2.20 product photos: list, SKU page, shared-barcode picker and count sheet (local backend, fresh server).
import os, time, sys
from playwright.sync_api import sync_playwright
from openpyxl import Workbook
from PIL import Image

BASE = os.environ.get("BASE", "http://localhost:8787")
CAM = os.environ.get("CAM", "/home/claude/scantest/cam/near.y4m")
OUT = "/tmp/ndd-ui"; os.makedirs(OUT, exist_ok=True)
ok = 0; bad = 0
TABMAP = {"Today": ("Overview", None), "Daily": ("Count", "Daily count"), "Monthly": ("Count", "Monthly stock take"), "Master": ("Count", "Monthly live counts"), "Dashboard": ("KPI", None), "Settings": ("Setup", "Settings"), "Count": ("Count", "Count here")}
def tab(pg, name):
    g, s = TABMAP[name]
    pg.click(f"#tabs button:text-is('{g}')")
    if s: pg.click(f".subtabs button:text-is('{s}')")

def sc(pg):
    # 2.19: the first page is the login; NDDs on the plant code are one tap away
    pg.wait_for_selector(":text('Start counting'), :text('Count with the plant code')")
    if pg.is_visible("text=Count with the plant code"): pg.click("text=Count with the plant code")
    pg.wait_for_selector("text=Start counting")
def check(name, cond, extra=""):
    global ok, bad
    if cond: ok += 1; print("  ✓", name)
    else: bad += 1; print("  ✗", name, str(extra)[:400])
def B(t): return f'button:has-text("{t}")'
def SB(t): return f'#sheet button:has-text("{t}")'

H = ["Plant","Name 1","Material","Material Description","Storage Location","Descr. of Storage Loc.","Batch","Unrestricted","Value Unrestricted","Restricted-Use Stock","Value Restricted","Quality Inspection","Value in QualInsp.","Blocked Stock","Value BlockedStock","Stock in Transit","Value in Transit"]
rows = [
 ["1501","NDD Alpha","340019","Richeese Wafer Ext  30% 16g (10x20pcs)","MW00","Main","20270315",2000,480,0,0,0,0,0,0,0,0],
 ["1501","NDD Alpha","344011","Ahh RCE 4g Ext20% (20pcs x 10box)","MW00","Main","20270501",400,240,0,0,0,0,0,0,0,0],
 ["1501","NDD Alpha","343121","NEXTAR CHO PIE RCO 96g (4pcs x 24ib) MYS","MW00","Main","20270501",96,240,0,0,0,0,0,0,0,0],
 ["1501","NDD Alpha","340001","Richeese Wafer Extra 30% 45g (6x10)","MW00","Main","",60,50,0,0,0,0,0,0,0,0],
 ["1502","NDD Beta","344012","Ahh RCE 4g Ext20% (36 Bags)","MW00","Main","20270315",720,96,0,0,0,0,0,0,0,0]]
wb = Workbook(); ws = wb.active; ws.append(["MB52 export"]); ws.append(H)
for r in rows: ws.append(r)
wb.save(f"{OUT}/mb52p.xlsx")
wb = Workbook(); ws = wb.active; ws.append(["Barcode","Item Code","UoM"])
for r in [["8993175532297","344011","PCS"],["8993175532297","344012","PCS"],["8993175532303","344011","BOX"]]: ws.append(r)
for c in ws["A"]: c.number_format = "@"
wb.save(f"{OUT}/barcodesp.xlsx")
for i in range(4): Image.new("RGB", (1200, 900), (40*i, 120, 200)).save(f"{OUT}/p{i}.jpg", quality=90)

def sign(pg, idx=0):
    c = pg.locator("#sheet canvas").nth(idx); c.evaluate("e => e.scrollIntoView({block: 'center'})"); pg.wait_for_timeout(150); b = c.bounding_box()
    pg.mouse.move(b["x"]+20, b["y"]+20); pg.mouse.down(); pg.mouse.move(b["x"]+120, b["y"]+60, steps=8); pg.mouse.move(b["x"]+200, b["y"]+30, steps=8); pg.mouse.up()
def code(pg, digits):
    for d in digits: pg.click(f".pad button:text-is('{d}')")
    pg.click("button:text-is('Next')")

def gate(pg, n=3):
    """warehouse photos come first: fill the blocking photo step if it shows"""
    try: pg.wait_for_selector("#modal.lock.on", timeout=4000)
    except Exception: return
    for i in range(n):
        os.utime(f"{OUT}/p{i}.jpg", None); pg.set_input_files("#sheet input[type=file]", f"{OUT}/p{i}.jpg"); pg.wait_for_selector(f"#sheet >> text={i + 1} of 5 photos", timeout=15000)
    pg.click("#sheet button.big1"); pg.wait_for_timeout(300)

with sync_playwright() as p:
    br = p.chromium.launch(executable_path="/usr/bin/google-chrome", args=["--no-sandbox"])
    errs = []
    def phone(w=390, h=844):
        ctx = br.new_context(viewport={"width": w, "height": h}, is_mobile=w < 600, has_touch=w < 600, geolocation={"latitude": 3.07, "longitude": 101.51, "accuracy": 12})
        ctx.grant_permissions(["geolocation"])
        ctx.route("https://nominatim.openstreetmap.org/**", lambda r: r.fulfill(status=200, content_type="application/json", headers={"Access-Control-Allow-Origin": "*"}, body='{"display_name":"Shah Alam"}'))
        pg = ctx.new_page(); pg.on("pageerror", lambda e: errs.append(str(e))); return pg
    ow = phone(1280, 900); ow.goto(BASE + "/?api=local"); ow.wait_for_selector("text=Welcome - first-time setup")
    ow.click(B("Start first-time setup"))
    ow.fill("input[placeholder='Setup code']", "SETUP-123"); ow.fill("input[placeholder^='New owner password']", "OwnerPass1"); ow.fill("input[placeholder='Repeat password']", "OwnerPass1")
    ow.click(SB("Save")); ow.wait_for_selector("text=Owner password set"); ow.click(SB("OK"))
    ow.fill("input[placeholder='Cycle count Nov week 4']", "Photo test"); ow.click(".choice:has-text('Total')"); ow.click(B("Save and continue"))
    ow.wait_for_selector("text=3. Upload the SAP MB52")
    ow.set_input_files(".card:has(h3:text-is('MB52 file')) input[type=file]", f"{OUT}/mb52p.xlsx"); ow.wait_for_selector("#sheet >> text=New branches in this MB52")
    ow.click(SB("Continue")); ow.wait_for_selector("#sheet >> text=Load MB52?"); ow.click(SB("Load")); ow.wait_for_selector("#sheet >> text=plant codes ready", timeout=20000); ow.click(SB("OK"))
    tab(ow, 'Settings'); ow.wait_for_selector("text=Pcs per Carton / Box")
    ow.fill(".card:has(h3:text-is('Pcs per Carton / Box')) textarea", "340019\t200\t20\n344011\t200\t20\n344012\t720\t20\n343121\t96\t4\n340001\t60\t10"); ow.click(B("Save factors")); ow.wait_for_selector("#sheet >> text=SKU(s) updated"); ow.click(SB("OK"))
    ow.set_input_files(".card:has(h3:text-is('Barcode master')) input[type=file]", f"{OUT}/barcodesp.xlsx"); ow.wait_for_selector("#sheet >> text=Load barcodes?"); ow.click(SB("Load")); ow.wait_for_selector("#sheet >> text=barcode(s) saved"); ow.click(SB("OK"))
    ow.click(B("Paste from Excel")); ow.fill("textarea[placeholder^='Paste 3 columns']", "Ali Rahman\tNDD Alpha\tCounter")
    ow.click(B("Replace team with pasted list")); ow.wait_for_selector("#sheet >> text=1 people."); ow.click(SB("OK"))
    tab(ow, 'Monthly'); ow.wait_for_selector("text=3. Upload the SAP MB52"); ow.click("main button:text-is('Continue')")
    ow.wait_for_selector("text=4. Review and open counting"); ow.click("main button:text-is('Open counting')"); ow.click("#sheet button:text-is('Open')"); ow.wait_for_selector(".state.open")

    op = phone(); op.goto(BASE + "/?api=local"); sc(op); code(op, "1501")
    op.wait_for_selector("text=Which team are you?"); op.click(".big:has-text('Ops team counts')")
    op.wait_for_selector("text=Who is counting?"); op.click(".big:has-text('Ali Rahman')"); op.click(B("Start ops count"))
    op.wait_for_selector("text=OPS COUNT"); gate(op)
    op.wait_for_selector(".sku .sthumb"); op.wait_for_timeout(800)
    n = op.locator(".sku img.sthumb").count(); check("SKU list shows product photos (3 of 4 SKUs have one)", n == 3, n)
    check("SKU without a photo shows its code", op.locator(".sku span.sthumb.code").count() == 1)
    op.screenshot(path=f"{OUT}/ph_list.png")
    op.click(".sku:has-text('340019') .skuh"); op.wait_for_selector("#skuv .phstrip img"); op.wait_for_timeout(600)
    check("SKU page shows carton, box and pack photos", op.locator("#skuv .phstrip figure").count() == 3, op.locator("#skuv .phstrip figure").count())
    op.screenshot(path=f"{OUT}/ph_sku.png"); op.click("#skuv button[aria-label='Back to list']")
    s = op.locator("input[type=search]").first; s.fill("8993175532297"); s.press("Enter")
    try: op.wait_for_selector(".ssheet .pick >> nth=1", timeout=8000)
    except Exception: op.screenshot(path=f"{OUT}/ph_fail.png"); print(op.inner_text("body")[:600]); raise
    op.wait_for_timeout(600)
    pk = op.inner_text(".ssheet"); check("shared barcode asks which SKU, the one with stock here first", pk.index("344011") < pk.index("344012") and "not in system stock here" in pk, pk)
    check("picker shows photos", op.locator(".ssheet .pick img").count() == 2)
    op.screenshot(path=f"{OUT}/ph_pick.png")
    op.click(".ssheet .pick:has-text('344011')"); op.wait_for_selector(".ssheet .wh-th.big"); op.wait_for_timeout(500)
    check("count sheet shows the photo", op.locator(".ssheet img.wh-th").count() == 1)
    op.screenshot(path=f"{OUT}/ph_count.png")
    print("page errors:", errs or "none")
    print(f"\n{ok} passed, {bad} failed"); sys.exit(1 if bad or errs else 0)
