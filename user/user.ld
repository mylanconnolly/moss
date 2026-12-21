/* Flat MOSS user image: MOSS header first, then text; page-aligned
 * boundaries so the kernel can map text R+X and everything after RW. */

ENTRY(_ustart)

SECTIONS
{
    . = 0x400000;

    .text : {
        KEEP(*(.text.uhdr))
        *(.text*)
    }
    . = ALIGN(4096);
    __utext_end = .;

    .rodata : { *(.rodata*) }
    .data : { *(.data*) }
    . = ALIGN(4096);
    __uload_end = .;

    /* The .bss spawn commits: every .bss section but the reserved ones
     * (`usys.reserved`, `.bss.~reserved`). */
    .bss : { *(.bss .bss.[!~]* COMMON) }
    . = ALIGN(4096);
    __ucommit_end = .;

    /* Reserved: address space the program commits as it grows
     * (DESIGN, "Committed memory"). Not charged at spawn. */
    .ureserve (NOLOAD) : { *(.bss.~*) }
    . = ALIGN(4096);
    __umem_end = .;

    /* No unwinder in moss userspace; ReleaseSafe emits these and they
     * must not spill past the accounted load image. */
    /DISCARD/ : { *(.eh_frame*) *(.ARM.exidx*) *(.comment) }

    __utext_size = __utext_end - 0x400000;
    __uload_size = __uload_end - 0x400000;
    __ucommit_size = __ucommit_end - 0x400000;
    __umem_size = __umem_end - 0x400000;
}
