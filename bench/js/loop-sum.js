// bench's `script` group, a placeholder until the suite lands: an
// integer loop (the interpreter's dispatch and number paths).
let s = 0;
for (let i = 0; i < 2000000; i++) s = (s + i * 7) % 1000003;
s;
