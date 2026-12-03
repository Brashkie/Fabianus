// SPDX-License-Identifier: GPL-3.0-or-later
//! Programas que se cargan desde un archivo (Hito 42): el lanzador.
//!
//! Huecos: 0, el servidor de archivos (Send, con marca); 1, la región de
//! datos que comparte con él y con el driver (Send y Recv, 16 páginas; el
//! kernel deja en sus primeras páginas el programa tests/elf_hello.rs); 2,
//! la capability Program del cargador (FB_PROGRAM_ELF); 3, un endpoint
//! propio con Recv, al que el kernel avisa cuando muere un hijo; 4, una
//! capability Program de otro programa (no es el cargador); 5, una región
//! con las páginas justas para otra copia del ELF, con Recv.
//!
//! El argumento: el modo en los 8 bits bajos, la longitud del ELF en los
//! bits 8 a 31 y, para medir, las vueltas desde el bit 32.
//!
//! Modo 1, pruebas: escribe el ELF en "/bin/hello", borra la región, lo
//! vuelve a leer del disco y lo lanza. Comprueba que el hijo ve sus datos
//! globales con su valor inicial (cada vez, aunque el anterior los
//! cambiara), que el código y los datos de solo lectura no se pueden
//! escribir ni los datos ejecutar, que el hijo no depende de la región
//! después de lanzarlo, y que no se lanza nada sin autoridad ni con un ELF
//! mal hecho, sin dejar nada a medias. Después, desde una imagen sellada
//! (Hito 43), y al final la pila bajo demanda (Hito 44): un hijo la usa
//! entera y otro se sale de ella.
//! Modo 2, medida: lanza el ELF de la región tantas veces como digan las
//! vueltas, de una en una (lanzar, esperar el aviso, leer el resultado y
//! soltar el registro), y sale con los ciclos del reloj que tardó.
//! Modo 3, medida: lo mismo desde una imagen sellada, creada antes de medir.
//!
//! Sale con 0 si todo fue bien; si no, con el paso en los bits 8 y
//! siguientes y el estado recibido en los 8 bits bajos.

#![no_std]
#![no_main]

use core::arch::asm;
use core::panic::PanicInfo;
use core::ptr::{read_volatile, write_volatile};
use fb_abi::*;
use fb_user::*;

const MODE_TESTS: u64 = 1;
const MODE_BENCH: u64 = 2;
const MODE_BENCH_IMAGE: u64 = 3;

const CAP_FS: u64 = 0;
const CAP_DATA: u64 = 1;
const CAP_LOADER: u64 = 2;
const CAP_HOME: u64 = 3;
const CAP_OTHER: u64 = 4;
const CAP_SMALL: u64 = 5;
const CHILD: u64 = 8;
const SPARE: u64 = 9;
/// La imagen sellada del programa (Hito 43).
const IMAGE: u64 = 10;
const EMPTY: u64 = 14;

const SEND: u64 = FB_RIGHT_SEND;
const PAGE: u64 = FB_PAGE_SIZE;
const SHARED: u64 = FB_USER_SHARED_BASE;
const PAGES: u64 = 16;
/// Las rutas van en la última página de la región.
const PATH_PAGE: u64 = PAGES - 1;

// Los modos de tests/elf_hello.rs.
const CHILD_GLOBALS: u64 = 1;
const CHILD_WRITE_TEXT: u64 = 2;
const CHILD_EXEC_DATA: u64 = 3;
const CHILD_WRITE_RODATA: u64 = 4;
const CHILD_QUICK: u64 = 5;
const CHILD_DEEP_STACK: u64 = 6;
const CHILD_STACK_OVERFLOW: u64 = 7;
const CHILD_DONE: u64 = 0xe1f_600d;

const INSTRUCTION_PAGE_FAULT: u64 = 12;
const STORE_PAGE_FAULT: u64 = 15;

// ELF: campos de la cabecera y de cada cabecera de programa.
const E_MACHINE: u64 = 18;
const E_ENTRY: u64 = 24;
const E_PHOFF: u64 = 32;
const E_PHNUM: u64 = 56;
const P_TYPE: u64 = 0;
const P_FLAGS: u64 = 4;
const P_OFFSET: u64 = 8;
const P_VADDR: u64 = 16;
const P_FILESZ: u64 = 32;
const P_MEMSZ: u64 = 40;
const PHENT: u64 = 56;

fn fail(step: u64, status: u64) -> ! {
    exit((step << 8) | (status & 0xff))
}

fn expect(step: u64, got: u64, wanted: u64) {
    if got != wanted {
        fail(step, got);
    }
}

fn rdtime() -> u64 {
    let time: u64;
    unsafe { asm!("csrr {}, time", out(reg) time, options(nomem, nostack)) };
    time
}

// ---------------------------------------------------------------------------
// La región y el servidor de archivos.

fn byte_at(offset: u64) -> *mut u8 {
    (SHARED + offset) as *mut u8
}

fn get(offset: u64, bytes: u64) -> u64 {
    let mut value = 0u64;
    for index in 0..bytes {
        value |= (unsafe { read_volatile(byte_at(offset + index)) } as u64) << (8 * index);
    }
    value
}

fn put(offset: u64, bytes: u64, value: u64) {
    for index in 0..bytes {
        unsafe { write_volatile(byte_at(offset + index), (value >> (8 * index)) as u8) };
    }
}

fn fs(words: [u64; 4]) -> [u64; 4] {
    let answer = call(CAP_FS, words);
    if answer.status != 0 {
        fail(0xff, answer.status);
    }
    answer.words
}

fn fs_ok(step: u64, words: [u64; 4]) -> [u64; 4] {
    let answer = fs(words);
    expect(step, answer[0], FB_FS_OK);
    answer
}

fn put_path(path: &[u8]) -> u64 {
    let base = PATH_PAGE * PAGE;
    for (index, byte) in path.iter().enumerate() {
        put(base + index as u64, 1, *byte as u64);
    }
    path.len() as u64
}

fn blocks(length: u64) -> u64 {
    (length + PAGE - 1) / PAGE
}

/// Escribe el ELF de la región en "/bin/hello".
fn install(length: u64) {
    fs_ok(10, [FB_FS_OP_FORMAT, 0, 0, 0]);
    let dir = put_path(b"/bin");
    let handle = fs_ok(11, [FB_FS_OP_CREATE, PATH_PAGE, dir, FB_FS_KIND_DIR])[1];
    fs_ok(12, [FB_FS_OP_CLOSE, handle, 0, 0]);
    let path = put_path(b"/bin/hello");
    let file = fs_ok(13, [FB_FS_OP_CREATE, PATH_PAGE, path, FB_FS_KIND_FILE])[1];
    for block in 0..blocks(length) {
        let bytes = (length - block * PAGE).min(PAGE);
        fs_ok(14, [FB_FS_OP_WRITE, file, block | (bytes << 32), block]);
    }
    fs_ok(15, [FB_FS_OP_CLOSE, file, 0, 0]);
}

fn erase(length: u64) {
    for offset in 0..blocks(length) * PAGE {
        put(offset, 1, 0);
    }
}

/// Lee "/bin/hello" del disco a la región.
fn load(step: u64, length: u64) {
    let path = put_path(b"/bin/hello");
    let found = fs_ok(step, [FB_FS_OP_LOOKUP, PATH_PAGE, path, 0]);
    expect(step + 1, found[2], length);
    for block in 0..blocks(length) {
        let read = fs_ok(step + 2, [FB_FS_OP_READ, found[1], block, block]);
        expect(step + 3, read[1], (length - block * PAGE).min(PAGE));
    }
    fs_ok(step + 4, [FB_FS_OP_CLOSE, found[1], 0, 0]);
}

// ---------------------------------------------------------------------------
// Hijos.

fn request() -> [u64; 3] {
    [CHILD, CAP_HOME, 0]
}

fn launch_with(loader: u64, region: u64, length: u64, argument: u64) -> u64 {
    spawn_elf(loader, &request(), argument, region, length)
}

fn launch(length: u64, argument: u64) -> u64 {
    launch_with(CAP_LOADER, CAP_DATA, length, argument)
}

/// Espera el aviso de que murió un hijo.
fn wait_child(step: u64) {
    loop {
        let message = recv(CAP_HOME);
        expect(step, message.status, 0);
        if message.kind == FB_MSG_SIGNAL && message.words[0] & FB_SIGNAL_CHILD != 0 {
            return;
        }
    }
}

/// Espera al hijo, comprueba cómo terminó y suelta su registro.
fn finish(step: u64, kind: u64, value: u64) {
    wait_child(step);
    let (status, got_kind, got_value) = proc_status(CHILD);
    expect(step + 1, status, 0);
    expect(step + 2, got_kind, kind);
    if got_value != value {
        fail(step + 3, got_value);
    }
    expect(step + 4, syscall3(FB_SYS_CAP_DELETE, CHILD, 0, 0), 0);
}

fn run(step: u64, length: u64, mode: u64, kind: u64, value: u64) {
    expect(step, launch(length, mode), 0);
    finish(step + 1, kind, value);
}

/// Un lanzamiento que el kernel rechaza no deja hijo.
fn refused(step: u64, got: u64, wanted: u64) {
    expect(step, got, wanted);
    let (status, _, _) = proc_status(CHILD);
    expect(step, status, FB_ERR_CAP);
}

// ---------------------------------------------------------------------------
// ELF mal hechos: se cambia un campo, se comprueba que no se lanza y se
// deja como estaba.

/// Dónde empieza la cabecera de programa del segmento cargable con esos
/// permisos (p_flags).
fn segment(flags: u64) -> u64 {
    let phoff = get(E_PHOFF, 8);
    for index in 0..get(E_PHNUM, 2) {
        let at = phoff + index * PHENT;
        if get(at + P_TYPE, 4) == 1 && get(at + P_FLAGS, 4) == flags {
            return at;
        }
    }
    fail(30, flags)
}

fn broken(step: u64, length: u64, offset: u64, bytes: u64, value: u64) {
    let saved = get(offset, bytes);
    put(offset, bytes, value);
    refused(step, launch(length, CHILD_QUICK), FB_ERR_INVALID);
    put(offset, bytes, saved);
}

fn refusals(length: u64) {
    // Sin autoridad: el cargador debe ser la capability Program del
    // cargador, con Send, y la región, una región con Recv.
    refused(40, launch_with(CAP_OTHER, CAP_DATA, length, CHILD_QUICK), FB_ERR_CAP);
    refused(41, launch_with(CAP_HOME, CAP_DATA, length, CHILD_QUICK), FB_ERR_CAP);
    refused(42, launch_with(EMPTY, CAP_DATA, length, CHILD_QUICK), FB_ERR_CAP);
    expect(43, syscall3(FB_SYS_CAP_DERIVE, CAP_LOADER, SPARE, 0), 0);
    refused(44, launch_with(SPARE, CAP_DATA, length, CHILD_QUICK), FB_ERR_CAP);
    expect(45, syscall3(FB_SYS_CAP_DELETE, SPARE, 0, 0), 0);
    refused(46, launch_with(CAP_LOADER, CAP_HOME, length, CHILD_QUICK), FB_ERR_CAP);
    refused(47, launch_with(CAP_LOADER, EMPTY, length, CHILD_QUICK), FB_ERR_CAP);
    expect(48, syscall3(FB_SYS_CAP_DERIVE, CAP_DATA, SPARE, SEND), 0);
    refused(49, launch_with(CAP_LOADER, SPARE, length, CHILD_QUICK), FB_ERR_CAP);
    expect(50, syscall3(FB_SYS_CAP_DELETE, SPARE, 0, 0), 0);
    // El cargador no es un programa de la tabla del kernel.
    refused(51, spawn(CAP_LOADER, &request(), CHILD_QUICK), FB_ERR_INVALID);

    // Longitudes imposibles: más que la región, o menos que una cabecera.
    refused(52, launch(PAGES * PAGE + 1, CHILD_QUICK), FB_ERR_INVALID);
    refused(53, launch(0, CHILD_QUICK), FB_ERR_INVALID);
    refused(54, launch(63, CHILD_QUICK), FB_ERR_INVALID);
    // Una longitud que no cabe en la región, aunque sí en un archivo.
    refused(55, launch_with(CAP_LOADER, CAP_SMALL, blocks(length) * PAGE + 1, CHILD_QUICK), FB_ERR_INVALID);

    // La cabecera.
    broken(60, length, 0, 1, 0x7e);
    broken(61, length, E_MACHINE, 2, 62);
    broken(62, length, E_PHNUM, 2, 0);
    broken(63, length, E_PHOFF, 8, u64::MAX - 8);
    let text = segment(5);
    let rodata = segment(4);
    let data = segment(6);
    let text_vaddr = get(text + P_VADDR, 8);
    // La entrada en datos, o desalineada.
    broken(64, length, E_ENTRY, 8, get(data + P_VADDR, 8));
    broken(65, length, E_ENTRY, 8, get(E_ENTRY, 8) + 1);
    // Escribible y ejecutable, o solo escribible.
    broken(66, length, text + P_FLAGS, 4, 7);
    broken(67, length, data + P_FLAGS, 4, 7);
    broken(68, length, rodata + P_FLAGS, 4, 2);
    // Fuera de la ventana de la imagen, o pisando otro segmento.
    broken(69, length, data + P_VADDR, 8, 0x1000);
    broken(70, length, data + P_VADDR, 8, text_vaddr);
    broken(71, length, data + P_MEMSZ, 8, 1 << 63);
    broken(72, length, data + P_MEMSZ, 8, 0x40000);
    // Más bytes del archivo que de memoria, o fuera del archivo.
    broken(73, length, data + P_FILESZ, 8, get(data + P_MEMSZ, 8) + 1);
    broken(74, length, rodata + P_OFFSET, 8, length + PAGE);
    broken(75, length, rodata + P_OFFSET, 8, get(rodata + P_OFFSET, 8) + 8);
    // Enlace dinámico o TLS.
    broken(76, length, rodata + P_TYPE, 4, 3);
    broken(77, length, rodata + P_TYPE, 4, 7);
}

fn tests(length: u64) -> ! {
    expect(1, region_map(CAP_DATA, SHARED), 0);
    install(length);
    erase(length);
    load(16, length);

    // Sus datos globales, dos veces: cada hijo empieza con los suyos.
    run(21, length, CHILD_GLOBALS, FB_PROC_EXITED, CHILD_DONE);
    run(27, length, CHILD_GLOBALS, FB_PROC_EXITED, CHILD_DONE);
    // W^X: ni escribir el código o los datos de solo lectura, ni ejecutar
    // los datos.
    run(33, length, CHILD_WRITE_TEXT, FB_PROC_FAULTED, STORE_PAGE_FAULT);
    run(80, length, CHILD_EXEC_DATA, FB_PROC_FAULTED, INSTRUCTION_PAGE_FAULT);
    run(86, length, CHILD_WRITE_RODATA, FB_PROC_FAULTED, STORE_PAGE_FAULT);

    refusals(length);
    run(92, length, CHILD_GLOBALS, FB_PROC_EXITED, CHILD_DONE);

    // El hijo tiene su copia: borrar la región justo después de lanzarlo
    // no le cambia nada.
    expect(98, launch(length, CHILD_GLOBALS), 0);
    erase(length);
    finish(99, FB_PROC_EXITED, CHILD_DONE);
    // Sin el programa en la región no se lanza nada; leído otra vez, sí.
    refused(105, launch(length, CHILD_QUICK), FB_ERR_INVALID);
    load(106, length);
    run(111, length, CHILD_GLOBALS, FB_PROC_EXITED, CHILD_DONE);
    // Desde la región justa.
    expect(117, launch_with(CAP_LOADER, CAP_SMALL, length, CHILD_GLOBALS), 0);
    finish(118, FB_PROC_EXITED, CHILD_DONE);
    images(length);
    demand(length);
    exit(0)
}

/// Hito 44: la pila llega al tocarla. Un hijo usa todas sus páginas, que
/// empiezan a cero; uno que se sale de ella falla.
fn demand(length: u64) {
    load(186, length);
    run(191, length, CHILD_DEEP_STACK, FB_PROC_EXITED, CHILD_DONE);
    run(193, length, CHILD_STACK_OVERFLOW, FB_PROC_FAULTED, STORE_PAGE_FAULT);
}

fn run_image(step: u64, image: u64, mode: u64, kind: u64, value: u64) {
    expect(step, spawn_image(image, &request(), mode), 0);
    finish(step + 1, kind, value);
}

/// Hito 43: el programa en una imagen sellada. Los hijos comparten su
/// código y ninguno puede cambiarlo; cada uno tiene sus datos.
fn images(length: u64) {
    // Las cuatro regiones del sistema están en uso: no cabe una imagen, y
    // el hueco sigue libre.
    expect(120, image_create(CAP_LOADER, CAP_DATA, length, IMAGE), FB_ERR_BUSY);
    expect(121, region_map(IMAGE, SHARED), FB_ERR_CAP);
    // Sin la región justa, sí.
    expect(122, syscall3(FB_SYS_CAP_DELETE, CAP_SMALL, 0, 0), 0);
    // Sin el cargador, en un hueco ocupado o con un ELF que no vale, no.
    expect(123, image_create(CAP_OTHER, CAP_DATA, length, IMAGE), FB_ERR_CAP);
    expect(124, image_create(CAP_LOADER, CAP_HOME, length, IMAGE), FB_ERR_CAP);
    expect(125, image_create(CAP_LOADER, CAP_DATA, length, CAP_HOME), FB_ERR_INVALID);
    expect(126, image_create(CAP_LOADER, CAP_DATA, 63, IMAGE), FB_ERR_INVALID);
    expect(127, image_create(CAP_LOADER, CAP_DATA, length, IMAGE), 0);
    // La imagen no depende del archivo.
    erase(length);

    run_image(130, IMAGE, CHILD_GLOBALS, FB_PROC_EXITED, CHILD_DONE);
    run_image(136, IMAGE, CHILD_GLOBALS, FB_PROC_EXITED, CHILD_DONE);
    // El código es de todos: escribirlo falla, y el siguiente hijo lo ve
    // igual. Tampoco se ejecutan los datos ni se escriben las constantes.
    run_image(142, IMAGE, CHILD_WRITE_TEXT, FB_PROC_FAULTED, STORE_PAGE_FAULT);
    run_image(148, IMAGE, CHILD_EXEC_DATA, FB_PROC_FAULTED, INSTRUCTION_PAGE_FAULT);
    run_image(154, IMAGE, CHILD_WRITE_RODATA, FB_PROC_FAULTED, STORE_PAGE_FAULT);
    run_image(160, IMAGE, CHILD_GLOBALS, FB_PROC_EXITED, CHILD_DONE);

    // Sin autoridad: una región que no es una imagen, otra capability, un
    // hueco vacío, o la imagen sin Recv.
    refused(166, spawn_image(CAP_DATA, &request(), CHILD_QUICK), FB_ERR_INVALID);
    refused(167, spawn_image(CAP_HOME, &request(), CHILD_QUICK), FB_ERR_CAP);
    refused(168, spawn_image(EMPTY, &request(), CHILD_QUICK), FB_ERR_CAP);
    expect(169, syscall3(FB_SYS_CAP_DERIVE, IMAGE, SPARE, FB_RIGHT_GRANT), 0);
    refused(170, spawn_image(SPARE, &request(), CHILD_QUICK), FB_ERR_CAP);
    expect(171, syscall3(FB_SYS_CAP_DELETE, SPARE, 0, 0), 0);

    // Se puede leer, como el archivo.
    expect(172, region_map(IMAGE, SHARED + PAGES * PAGE), 0);

    // Un hijo sigue vivo aunque se borre la imagen; después ya no se lanza.
    expect(173, spawn_image(IMAGE, &request(), CHILD_GLOBALS), 0);
    expect(174, syscall3(FB_SYS_CAP_DELETE, IMAGE, 0, 0), 0);
    finish(175, FB_PROC_EXITED, CHILD_DONE);
    refused(180, spawn_image(IMAGE, &request(), CHILD_QUICK), FB_ERR_CAP);
}

fn bench(length: u64, rounds: u64, image: bool) -> ! {
    if image && image_create(CAP_LOADER, CAP_DATA, length, IMAGE) != 0 {
        fail(5, 0);
    }
    let begin = rdtime();
    for _ in 0..rounds {
        let status = if image {
            spawn_image(IMAGE, &request(), CHILD_QUICK)
        } else {
            launch(length, CHILD_QUICK)
        };
        if status != 0 {
            fail(1, 0);
        }
        wait_child(2);
        let (status, kind, value) = proc_status(CHILD);
        if status != 0 || kind != FB_PROC_EXITED || value != 0 {
            fail(3, status);
        }
        if syscall3(FB_SYS_CAP_DELETE, CHILD, 0, 0) != 0 {
            fail(4, 0);
        }
    }
    exit(rdtime() - begin)
}

#[no_mangle]
#[link_section = ".text.entry"]
pub extern "C" fn _start(argument: u64) -> ! {
    let length = (argument >> 8) & 0xff_ffff;
    match argument & 0xff {
        MODE_TESTS => tests(length),
        MODE_BENCH => bench(length, argument >> 32, false),
        MODE_BENCH_IMAGE => bench(length, argument >> 32, true),
        _ => exit(0xfe),
    }
}

#[panic_handler]
fn panic(_: &PanicInfo) -> ! {
    exit(0xfd)
}
