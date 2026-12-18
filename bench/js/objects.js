// bench's `script` group, a placeholder until the suite lands: objects
// made, read through their properties and sorted (allocation, property
// lookups, calls through a comparator).
const items = [];
for (let i = 0; i < 100000; i++) items.push({ id: i, key: (i * 7919) % 100003, name: "item" + i });
items.sort((a, b) => a.key - b.key);
let total = 0;
for (const it of items) total += it.key + it.name.length;
total;
