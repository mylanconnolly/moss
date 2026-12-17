// The card's shadow-tree style, imported on demand by components.js.
// The host is a green block. `::slotted` colours the slotted title,
// and the page's own `.label` rule wins over it (CSS Cascade's context:
// for normal declarations the outer tree's rule wins).
export const cardStyle = `
  :host { display: block; width: 300px; padding: 10px; background: rgb(34, 170, 68) }
  .frame { border: 2px solid rgb(0, 0, 0) }
  h2 { margin: 0; font-size: 20px }
  ::slotted(span) { color: rgb(255, 255, 255) }
`;
