// bench's `script` group, a placeholder until the suite lands: strings
// built, split, joined and searched (what a page's scripts do most).
const parts = [];
for (let i = 0; i < 50000; i++) parts.push("w" + (i % 977));
const text = parts.join(" ");
const words = text.split(" ");
let hits = 0;
for (const w of words) if (w.indexOf("9") >= 0) hits++;
hits + text.length;
