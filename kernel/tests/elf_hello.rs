// SPDX-License-Identifier: GPL-3.0-or-later
//! Un programa ELF que se carga desde un archivo (Hito 42), con datos
//! globales: los de `.data` empiezan con su valor, los de `.bss` a cero, y
//! los dos se pueden escribir. Sus segmentos tienen los permisos que pide
//! tests/program.ld.
//!
//! El argumento es el modo:
//!   1: comprueba sus datos globales, los cambia y sale con DONE (o con el
//!      paso que falló, menor que 256);
//!   2: escribe en su propio código (debe fallar con scause 15);
//!   3: salta a sus datos (debe fallar con scause 12);
//!   4: escribe en sus datos de solo lectura (debe fallar con scause 15);
//!   5: sale con 0 en cuanto empieza (para medir);
//!   6: toca todas las páginas de su pila por debajo de la actual (Hito
//!      44): cada una empieza a cero y guarda lo que se escribe; sale con
//!      DONE o con el paso que falló;
//!   7: escribe justo debajo de su pila (debe fallar con scause 15).

#![no_std]
#![no_main]

// fb_user depende de fb_abi: sin nombrarla, rustc no la encuentra.
extern crate fb_abi;

use core::arch::asm;
use core::panic::PanicInfo;
use core::ptr::{addr_of, addr_of_mut, read_volatile, write_volatile};
use fb_user::exit;

/// Lo que devuelve el modo 1 si todo fue bien.
pub const DONE: u64 = 0xe1f_600d;

const MODE_GLOBALS: u64 = 1;
const MODE_WRITE_TEXT: u64 = 2;
const MODE_EXEC_DATA: u64 = 3;
const MODE_WRITE_RODATA: u64 = 4;
const MODE_QUICK: u64 = 5;
const MODE_DEEP_STACK: u64 = 6;
const MODE_STACK_OVERFLOW: u64 = 7;

const PAGE: u64 = fb_abi::FB_PAGE_SIZE;
const STACK_TOP: u64 = fb_abi::FB_USER_STACK_TOP;
const STACK_BOTTOM: u64 = STACK_TOP - fb_abi::FB_USER_STACK_PAGES * PAGE;

/// En `.data`: empieza con este valor.
static mut COUNTER: u64 = 0x5eed_1234_abcd_0042;
/// En `.bss`: más de una página, toda a cero al empezar.
static mut ZEROS: [u64; 1100] = [0; 1100];
/// En `.rodata`.
static TABLE: [u64; 4] = [0x7ab1e, 0x2b, 0x3c, 0x4d];

fn check(step: u64, ok: bool) {
    if !ok {
        exit(step);
    }
}

fn globals() -> ! {
    unsafe {
        check(1, read_volatile(addr_of!(COUNTER)) == 0x5eed_1234_abcd_0042);
        let zeros = addr_of_mut!(ZEROS) as *mut u64;
        for index in 0..1100 {
            check(2, read_volatile(zeros.add(index)) == 0);
        }
        check(3, read_volatile(addr_of!(TABLE[0])) == 0x7ab1e);
        for index in 0..1100 {
            write_volatile(zeros.add(index), index as u64 * 3);
        }
        write_volatile(addr_of_mut!(COUNTER), 77);
        let mut sum = 0u64;
        for index in 0..1100 {
            sum += read_volatile(zeros.add(index));
        }
        check(4, sum == 3 * 1099 * 1100 / 2);
        check(5, read_volatile(addr_of!(COUNTER)) == 77);
    }
    exit(DONE)
}

/// Las páginas de la pila por debajo de la que usa ahora: nadie las ha
/// tocado, así que llegan a cero en el primer acceso.
fn deep_stack() -> ! {
    let sp: u64;
    unsafe { asm!("mv {0}, sp", out(reg) sp, options(nomem, nostack)) };
    let first = (sp & !(PAGE - 1)) - PAGE;
    check(10, first >= STACK_BOTTOM && sp < STACK_TOP);
    unsafe {
        let mut page = first;
        loop {
            // Una palabra en mitad de cada página, y la primera y la última.
            for offset in [0, PAGE / 2, PAGE - 8] {
                let word = (page + offset) as *mut u64;
                check(11, read_volatile(word) == 0);
                write_volatile(word, page + offset);
            }
            if page == STACK_BOTTOM {
                break;
            }
            page -= PAGE;
        }
        let mut page = first;
        loop {
            for offset in [0, PAGE / 2, PAGE - 8] {
                check(12, read_volatile((page + offset) as *const u64) == page + offset);
            }
            if page == STACK_BOTTOM {
                break;
            }
            page -= PAGE;
        }
    }
    exit(DONE)
}

#[no_mangle]
#[link_section = ".text.entry"]
pub extern "C" fn _start(argument: u64) -> ! {
    match argument {
        MODE_GLOBALS => globals(),
        MODE_WRITE_TEXT => unsafe {
            write_volatile(_start as *const () as *mut u32, 0);
            exit(6)
        },
        MODE_EXEC_DATA => unsafe {
            let target: extern "C" fn() = core::mem::transmute(addr_of!(COUNTER));
            target();
            exit(7)
        },
        MODE_WRITE_RODATA => unsafe {
            write_volatile(addr_of!(TABLE) as *mut u64, 0);
            exit(8)
        },
        MODE_QUICK => exit(0),
        MODE_DEEP_STACK => deep_stack(),
        MODE_STACK_OVERFLOW => unsafe {
            write_volatile((STACK_BOTTOM - 8) as *mut u64, 1);
            exit(13)
        },
        _ => exit(9),
    }
}

#[panic_handler]
fn panic(_: &PanicInfo) -> ! {
    exit(0xfb)
}
