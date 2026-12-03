/* SPDX-License-Identifier: GPL-3.0-or-later */
/*
 * Programa ELF que el kernel carga desde un archivo (Hito 42). A diferencia
 * de las imágenes planas, tiene datos modificables: tres segmentos, cada uno
 * en sus propias páginas, nunca escribibles y ejecutables a la vez (lo que
 * exige spark/src/elf_check.ads). Todo cabe en la ventana de la imagen,
 * [FB_ELF_IMAGE_BASE, FB_ELF_IMAGE_LIMIT).
 */
ENTRY(_start)

PHDRS
{
    text   PT_LOAD FLAGS(5);  /* R X */
    rodata PT_LOAD FLAGS(4);  /* R */
    data   PT_LOAD FLAGS(6);  /* R W */
}

SECTIONS
{
    /* La primera página queda para las cabeceras, que no se cargan. */
    . = 0x100001000;

    .text : {
        *(.text.entry)
        *(.text .text.*)
    } :text

    . = ALIGN(4096);
    .rodata : {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    } :rodata

    . = ALIGN(4096);
    .data : {
        *(.data .data.*)
        *(.sdata .sdata.*)
    } :data
    .bss : {
        *(.sbss .sbss.*)
        *(.bss .bss.*)
        *(COMMON)
    } :data

    /DISCARD/ : {
        *(.eh_frame .eh_frame_hdr .comment .note .note.* .riscv.attributes)
    }
}
