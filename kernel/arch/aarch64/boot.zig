//! Boot entry: the only assembly between QEMU and kmain.
//!
//! The kernel boots as a raw arm64 Image (Linux boot protocol): the 64-byte
//! header below tells the loader to place us at RAM base + 0x80000 and
//! guarantees x0 = physical address of the devicetree blob, MMU and caches
//! off. QEMU's virt machine only puts a DTB in guest RAM for this protocol —
//! ELF loads get none. Only core 0 runs at boot; secondaries wait for PSCI
//! CPU_ON (Phase 2).
//!
//! The kernel links in the high half, so this code runs below its link
//! address until the MMU is on: it must stay position-independent, converting
//! linker symbols to physical with the KERNEL_VIRT_OFFSET constant and never
//! using adrp. It builds one coarse L1 table — 1GB blocks: the first 4GB
//! as normal RAM, executable, and the board's console GB as a device
//! (the linker script's BOARD_DEV_L1) — shared by TTBR0 (identity, for the
//! enable transition) and TTBR1 (direct map; both halves index identically
//! here, so one table serves). kmain later rebuilds TTBR1 with 4K-granular
//! W^X from the real memory map and disables TTBR0 via TCR.EPD0.
//!
//! Entered at EL2 (virtualization=on), the kernel makes itself a VHE host
//! first — HCR_EL2.E2H|TGE|RW — so that every EL1-named system register
//! below names its EL2 counterpart and EL0 traps straight to EL2; the
//! rest of the kernel is unchanged. Entered at EL1, it runs there.
//!
//! Before the enable: the TLB and the instruction cache are invalidated
//! (firmware ran its own translation regime). The data cache is not —
//! the Image protocol has the loader hand over with it off and the image
//! cleaned to memory. Not yet proven on real hardware.
//!
//! TCR 0x2b5193519: T0SZ=T1SZ=25 (39-bit), 4K granules both halves, WB WA
//! inner-shareable walks, 40-bit IPS. MAIR: idx0 Device-nGnRnE, idx2 Normal uncached (for a frame buffer), idx1 Normal
//! WB WA.

comptime {
    asm (
        \\.section .text.boot, "ax"
        \\.global _image_header
        \\_image_header:
        \\        b       _start                          // code0
        \\        .word   0                               // code1
        \\        .quad   0x80000                         // text_offset from 2M-aligned RAM base
        \\        .quad   __image_size                    // incl. BSS + boot stack (from linker script)
        \\        .quad   2                               // flags: little-endian, 4K pages
        \\        .quad   0
        \\        .quad   0
        \\        .quad   0
        \\        .ascii  "ARM\x64"
        \\        .word   0
        \\.global _start
        \\_start:
        \\        // x0 (DTB pointer) is preserved untouched through to kmain.
        \\        mrs     x1, mpidr_el1
        \\        and     x1, x1, #0xff
        \\        cbz     x1, 2f
        \\1:      wfe
        \\        b       1b
        \\2:
        \\        // Entered at EL2 (QEMU virt with virtualization=on)? Then run
        \\        // as a VHE host: HCR_EL2.E2H|TGE|RW. From here every EL1-named
        \\        // system register (SCTLR, TCR, TTBRx, MAIR, VBAR, ELR, SPSR,
        \\        // ESR, FAR, TPIDR, CNTKCTL, CNTP_*) names its EL2 counterpart,
        \\        // EL0 traps straight to EL2, and the kernel below is unchanged.
        \\        mrs     x2, CurrentEL
        \\        cmp     x2, #8
        \\        b.ne    20f
        \\        ldr     x2, =0x480000000               // E2H | RW
        \\        orr     x2, x2, #(1 << 27)              // TGE
        \\        msr     hcr_el2, x2
        \\        isb
        \\        // The GIC's system-register interface, where the core has
        \\        // one (ID_AA64PFR0_EL1.GIC): a GICv2 machine does not, and
        \\        // ICC_SRE_EL2 is undefined there.
        \\        mrs     x2, id_aa64pfr0_el1
        \\        ubfx    x2, x2, #24, #4
        \\        cbz     x2, 20f
        \\        mov     x2, #0x9                        // ICC_SRE_EL2: SRE | Enable
        \\        msr     icc_sre_el2, x2
        \\        isb
        \\20:
        \\        ldr     x10, =0xffffff8000000000        // KERNEL_VIRT_OFFSET
        \\
        \\        // Clear BSS (physical addresses; boot L1 table lives inside).
        \\        ldr     x1, =__bss_start
        \\        sub     x1, x1, x10
        \\        ldr     x2, =__bss_end
        \\        sub     x2, x2, x10
        \\3:      cmp     x1, x2
        \\        b.hs    4f
        \\        str     xzr, [x1], #8
        \\        b       3b
        \\4:
        \\        // Coarse boot L1: [0..3] = 1GB normal RAM blocks, then the
        \\        // board's console block (BOARD_DEV_L1: its GB, as a device)
        \\        // over whichever entry that is — entry 0 on virt, whose RAM
        \\        // starts at 1GB; entry 65 on the Pi 5, whose RAM starts at 0.
        \\        ldr     x1, =__boot_l1_table
        \\        sub     x1, x1, x10
        \\        ldr     x2, =0x0040000000000705         // normal: UXN|AF|SH=inner|AttrIdx1|block
        \\        mov     x3, #0
        \\5:      cmp     x3, #4
        \\        b.hs    6f
        \\        lsl     x4, x3, #30
        \\        orr     x5, x2, x4
        \\        str     x5, [x1, x3, lsl #3]
        \\        add     x3, x3, #1
        \\        b       5b
        \\6:
        \\        ldr     x2, =0x0060000000000401         // device: UXN|PXN|AF|AttrIdx0|block
        \\        ldr     x3, =BOARD_DEV_L1
        \\        lsl     x4, x3, #30
        \\        orr     x2, x2, x4
        \\        str     x2, [x1, x3, lsl #3]
        \\        // Nothing stale from firmware's own translation regime.
        \\        tlbi    vmalle1
        \\        ic      iallu
        \\        dsb     nsh
        \\        isb
        \\        ldr     x2, =0x44ff00
        \\        msr     mair_el1, x2
        \\        ldr     x2, =0x2b5193519
        \\        msr     tcr_el1, x2
        \\        msr     ttbr0_el1, x1
        \\        msr     ttbr1_el1, x1
        \\        dsb     ish
        \\        isb
        \\        mrs     x2, sctlr_el1
        \\        ldr     x3, =0x4001005                  // UCI | M | C | I (SPAN stays 0: exception entry arms PAN). UCI: a driver cleans its own DMA buffers out of the cache (dc cvac) on a machine whose devices read memory behind it
        \\        orr     x2, x2, x3
        \\        msr     sctlr_el1, x2
        \\        isb
        \\
        \\        // High half from here on.
        \\        ldr     x1, =__boot_stack_top
        \\        mov     sp, x1
        \\        ldr     x1, =kmain
        \\        br      x1
        \\
        \\// PSCI CPU_ON entry for secondary cores (called with its physical
        \\// address). Same MMU setup as the primary, reusing the boot L1
        \\// table core 0 left in place; the stack is handed over in the
        \\// __secondary_stack global (cores are brought up one at a time).
        \\.global _secondary_start
        \\_secondary_start:
        \\        // Same EL2 host setup as the primary.
        \\        mrs     x2, CurrentEL
        \\        cmp     x2, #8
        \\        b.ne    21f
        \\        ldr     x2, =0x480000000               // E2H | RW
        \\        orr     x2, x2, #(1 << 27)              // TGE
        \\        msr     hcr_el2, x2
        \\        isb
        \\        mrs     x2, id_aa64pfr0_el1
        \\        ubfx    x2, x2, #24, #4
        \\        cbz     x2, 21f
        \\        mov     x2, #0x9                        // ICC_SRE_EL2: SRE | Enable
        \\        msr     icc_sre_el2, x2
        \\        isb
        \\21:
        \\        ldr     x10, =0xffffff8000000000
        \\        ldr     x1, =__boot_l1_table
        \\        sub     x1, x1, x10
        \\        tlbi    vmalle1
        \\        ic      iallu
        \\        dsb     nsh
        \\        isb
        \\        ldr     x2, =0x44ff00
        \\        msr     mair_el1, x2
        \\        ldr     x2, =0x2b5193519
        \\        msr     tcr_el1, x2
        \\        msr     ttbr0_el1, x1
        \\        msr     ttbr1_el1, x1
        \\        dsb     ish
        \\        isb
        \\        mrs     x2, sctlr_el1
        \\        ldr     x3, =0x4001005
        \\        orr     x2, x2, x3
        \\        msr     sctlr_el1, x2
        \\        isb
        \\        ldr     x1, =__secondary_stack
        \\        ldr     x1, [x1]
        \\        mov     sp, x1
        \\        ldr     x1, =secondaryEntry
        \\        br      x1
    );
}
