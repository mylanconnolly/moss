// The components fixture's module: a custom element with a shadow root
// styled by a constructed sheet it adopts, whose text comes from a
// dynamically imported module; slots for the host's children; an event
// from inside the shadow tree seen retargeted outside it. The page's
// title says what was seen, for the drill to read.
const { cardStyle } = await import("./components-style.js");

const sheet = new CSSStyleSheet();
sheet.replaceSync(cardStyle);

class XCard extends HTMLElement {
  static get observedAttributes() { return ["tone"]; }
  constructor() {
    super();
    const root = this.attachShadow({ mode: "open" });
    root.adoptedStyleSheets = [sheet];
    root.innerHTML = '<div class="frame"><h2 id="heading"><slot name="title">Untitled</slot></h2><slot></slot><slot name="missing"><em>fallback</em></slot></div>';
    this.changes = 0;
  }
  connectedCallback() { this.connected = true; }
  attributeChangedCallback() { this.changes += 1; }
}
customElements.define("x-card", XCard);

const card = document.getElementById("card");
card.setAttribute("tone", "warm");
let seen = "none";
card.addEventListener("click", (e) => { seen = e.target.id || e.target.localName; });
card.shadowRoot.getElementById("heading").click();
const titleSlot = card.shadowRoot.querySelector("slot[name=title]");
const parts = [
  card instanceof XCard && card.connected ? "upgraded" : "not-upgraded",
  "changes=" + card.changes,
  "slotted=" + titleSlot.assignedNodes().length,
  "fallback=" + card.shadowRoot.querySelector("slot[name=missing]").assignedNodes({ flatten: true }).length,
  "retarget=" + seen,
  "declared=" + (document.getElementById("declared").shadowRoot ? "yes" : "no"),
  "loader=" + (window.loaderSaw || "none"),
];
// The loader's `load` comes after the module ran: read it a turn later.
setTimeout(() => {
  parts[parts.length - 1] = "loader=" + (window.loaderSaw || "none");
  document.title = "moss fixture: components " + parts.join(" ");
}, 0);
