# msh benchmarks

`msh.txt` is one statement to a line. `mshbench.zig` runs each in a
fresh statement arena and prints how long it took and how much the
statement allocated before it finished: the number that matters on
moss, where a statement has 2 MB at a prompt and 1 MB in a script.

    zig build-exe -OReleaseSafe --dep mshl -Mroot=tools/bench/mshbench.zig \
        -Mmshl=lib/mshl.zig -femit-bin=/tmp/mshbench
    /tmp/mshbench tools/bench/msh.txt

The baseline (2026-12-08, the build machine) is in ROADMAP.md under
"msh for real programs". Each step of that work is measured against it.

To see where the time goes, build it the same way and run `perf record`
on it, then `perf report` and `perf annotate -s mshl.Interp.<function>`.
That is how step 6 found that answers handed back by value were most
of the cost. `fib 24` is 11 ms and the million-item pipeline 132 ms
after that step, on the same machine.
