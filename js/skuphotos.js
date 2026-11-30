/* Product photos in assets/sku/<code>-<ctn|box|pcs>.webp, from the product master (catalogs, Pie PDF, MALAYSIA.zip 3D renders).
   Generated from Nabati_MY_Product_Master_30Nov2026.xlsx - regenerate, don't edit by hand. */
import { el } from "./ui.js";

export var PHOTOS = {
  "320586": ["pcs"],
  "323625": ["box", "pcs"],
  "331117": ["ctn", "pcs"],
  "340000": ["pcs"],
  "340017": ["box", "pcs"],
  "340018": ["box", "pcs"],
  "340019": ["ctn", "box", "pcs"],
  "340020": ["ctn", "box", "pcs"],
  "340023": ["box"],
  "340024": ["pcs"],
  "340027": ["pcs"],
  "340028": ["box", "pcs"],
  "340029": ["box", "pcs"],
  "340030": ["pcs"],
  "340031": ["pcs"],
  "340034": ["pcs"],
  "340103": ["box"],
  "340106": ["pcs"],
  "340107": ["pcs"],
  "340108": ["box", "pcs"],
  "340109": ["box", "pcs"],
  "340110": ["pcs"],
  "340113": ["pcs"],
  "340202": ["pcs"],
  "340303": ["pcs"],
  "340304": ["pcs"],
  "340400": ["box", "pcs"],
  "340401": ["box", "pcs"],
  "340905": ["pcs"],
  "340906": ["pcs"],
  "340907": ["pcs"],
  "340910": ["box"],
  "340911": ["box"],
  "340912": ["pcs"],
  "340913": ["pcs"],
  "342003": ["box", "pcs"],
  "342004": ["box", "pcs"],
  "342005": ["box"],
  "342103": ["box", "pcs"],
  "342104": ["box", "pcs"],
  "342105": ["box"],
  "342208": ["ctn", "pcs"],
  "342250": ["box"],
  "342900": ["box", "pcs"],
  "342901": ["box"],
  "343004": ["pcs"],
  "343107": ["pcs"],
  "343109": ["box"],
  "343112": ["box", "pcs"],
  "343113": ["box", "pcs"],
  "343114": ["box", "pcs"],
  "343116": ["box", "pcs"],
  "343121": ["ctn", "box", "pcs"],
  "343122": ["box", "pcs"],
  "343123": ["box"],
  "343901": ["box"],
  "343902": ["box"],
  "343903": ["box"],
  "343905": ["pcs"],
  "343907": ["box", "pcs"],
  "343908": ["box", "pcs"],
  "343909": ["box", "pcs"],
  "343910": ["pcs"],
  "343911": ["box", "pcs"],
  "343912": ["box", "pcs"],
  "343919": ["box", "pcs"],
  "344005": ["pcs"],
  "344006": ["pcs"],
  "344007": ["pcs"],
  "344011": ["box", "pcs"],
  "344012": ["box"],
  "344013": ["box", "pcs"],
  "344015": ["box"],
  "344016": ["box", "pcs"],
  "344101": ["box", "pcs"],
  "344102": ["box"],
  "344103": ["box", "pcs"],
  "344104": ["box", "pcs"],
  "344106": ["box"],
  "344107": ["box", "pcs"],
  "344400": ["box", "pcs"],
  "344401": ["box"],
  "344900": ["box", "pcs"],
  "344901": ["box", "pcs"],
  "344902": ["box", "pcs"],
  "344903": ["box", "pcs"],
  "344905": ["box"],
  "344906": ["box", "pcs"],
  "344907": ["box", "pcs"],
  "346100": ["box", "pcs"],
  "346901": ["box", "pcs"],
  "347900": ["box", "pcs"],
  "347901": ["box", "pcs"],
  "347902": ["box", "pcs"],
  "347903": ["box", "pcs"],
  "347904": ["box", "pcs"],
  "347905": ["box", "pcs"],
  "347907": ["box", "pcs"],
  "347908": ["box", "pcs"],
  "347909": ["box", "pcs"]
};

/* url of a photo: the unit asked for, or the best one (pack first, then box, then carton) */
export function photo(code, u) {
  var p = PHOTOS[code]; if (!p) return null;
  if (u) return p.indexOf(u) >= 0 ? "assets/sku/" + code + "-" + u + ".webp" : null;
  return "assets/sku/" + code + "-" + p[p.length - 1] + ".webp";
}
/* small picture for lists; SKUs without a photo show their code instead */
export function thumb(code, cls) {
  var u = photo(code);
  return u ? el("img", { class: cls || "wh-th", src: u, alt: "", loading: "lazy" }) : el("span", { class: (cls || "wh-th") + " code", text: code });
}
/* every picture of a SKU (carton, box, pack) side by side, to recognise it on the shelf */
export function photoStrip(code) {
  var p = PHOTOS[code]; if (!p) return null;
  var lab = { ctn: "Carton", box: "Box / bag", pcs: "Pack" };
  return el("div", { class: "phstrip" }, p.slice().reverse().map(function (u) {
    return el("figure", {}, el("img", { src: photo(code, u), alt: lab[u], loading: "lazy" }), el("figcaption", { text: lab[u] }));
  }));
}
