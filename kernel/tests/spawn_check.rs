// SPDX-License-Identifier: GPL-3.0-or-later
//! Procesos que crean procesos (Hito 41): un lanzador y sus hijos.
//!
//! El argumento, en sus 8 bits bajos, es el modo; el resto, sus datos.
//!
//! Modo 1, pruebas. Hueco 1: capability Program del programa `exit_arg`
//! (sale con su argumento); hueco 2: Program de este mismo programa; hueco
//! 3: un endpoint propio con Send, Recv y Grant, sin marca. Lanza hijos y
//! comprueba lo que devuelve el kernel: el resultado de cada uno, los
//! avisos al morir, que no se puede lanzar ni dar nada sin autoridad, que
//! las marcas nuevas son distintas, que un hijo matado o que falla se ve
//! así, que los zombis ocupan registro hasta soltarlos y que un nieto
//! lanzado por un hijo con una marca sacada de la suya sobrevive a su padre.
//!
//! Modo 2: con un endpoint en el hueco 0, envía TALK_WORD y sale con 0.
//! Modo 3: duerme para siempre (hasta que lo maten).
//! Modo 4: con un endpoint con Grant en el hueco 0 y este programa en el 1,
//! envía PARENT_WORD, lanza un nieto en modo 5 con una marca nueva sacada de
//! la suya y sale sin esperarlo.
//! Modo 5: espera unos milisegundos, envía GRAND_WORD por el hueco 0 y sale.
//! Modo 6, archivos. Hueco 1: Program de `fs_check`; hueco 3: endpoint
//! propio con Recv; hueco 4: el endpoint del servidor de archivos con Send
//! y Grant, sin marca; hueco 5: la región de datos; hueco 6: la consola.
//! Lanza un cliente que formatea y crea "hold" y después, uno tras otro,
//! tantos guardianes como diga el argumento (bits 8 y siguientes), cada uno
//! con una marca nueva: abren "hold" 16 veces y salen sin despedirse. El
//! siguiente empieza sin esperar a que el servidor suelte la fila del
//! anterior.
//! Modo 7, medida. Hueco 1: Program de `exit_arg`; hueco 3: endpoint
//! propio. Lanza tantos hijos como digan los bits 8 y siguientes, de uno en
//! uno: lanzar, esperar el aviso, leer el resultado y soltar el registro.
//! Sale con los ciclos del reloj (rdtime) que tardó en total.
//! Modo 8: falla escribiendo en la dirección 0.
//! Modo 9: con `exit_arg` en el hueco 1 y un endpoint propio con Recv en el
//! 3, lanza un hijo, espera a que muera y sale sin soltarlo: el kernel
//! debe soltar el zombi al morir el padre.
//!
//! Sale con 0 si todo fue bien; si no, con el paso en los bits 8 y
//! siguientes y el estado recibido en los 8 bits bajos.

#![no_std]
#![no_main]

use core::arch::asm;
use core::panic::PanicInfo;
use core::ptr::write_volatile;
use fb_abi::*;
use fb_user::*;

const MODE_TESTS: u64 = 1;
const MODE_TALK: u64 = 2;
const MODE_SLEEP: u64 = 3;
const MODE_PARENT: u64 = 4;
const MODE_LATE_TALK: u64 = 5;
const MODE_FILES: u64 = 6;
const MODE_BENCH: u64 = 7;
const MODE_FAULT: u64 = 8;
const MODE_ABANDON: u64 = 9;

const CAP_TALK: u64 = 0;
const CAP_EXIT: u64 = 1;
const CAP_SELF: u64 = 2;
const CAP_HOME: u64 = 3;
const CAP_FS: u64 = 4;
const CAP_DATA: u64 = 5;
const CAP_CONSOLE: u64 = 6;
/// Donde el lanzador recibe la capability de su hijo, y uno libre.
const CHILD: u64 = 8;
const SPARE: u64 = 9;
const EMPTY: u64 = 14;

const NONE: u64 = FB_CAP_SLOT_NONE;
const SEND: u64 = FB_RIGHT_SEND;
const RECV: u64 = FB_RIGHT_RECV;
const GRANT: u64 = FB_RIGHT_GRANT;
const MINT: u64 = FB_SPAWN_MINT;

const TALK_WORD: u64 = 0x7a1c;
const PARENT_WORD: u64 = 0x9a2e;
const GRAND_WORD: u64 = 0x6a2d;

/// scause de una escritura en una página sin mapear.
const STORE_PAGE_FAULT: u64 = 15;

const MAX_WORDS: usize = (FB_SPAWN_HEADER_WORDS + FB_SPAWN_ENTRY_WORDS * FB_CAP_SLOTS) as usize;

fn fail(step: u64, status: u64) -> ! {
    exit((step << 8) | (status & 0xff))
}

fn expect(step: u64, got: u64, wanted: u64) {
    if got != wanted {
        fail(step, got);
    }
}

fn sys_ok(step: u64, number: u64, first: u64, second: u64, third: u64) {
    expect(step, syscall3(number, first, second, third), 0);
}

fn rdtime() -> u64 {
    let time: u64;
    unsafe { asm!("csrr {}, time", out(reg) time, options(nomem, nostack)) };
    time
}

/// Una petición de FB_SYS_SPAWN: hueco de la capability del hijo, hueco
/// del endpoint al que avisar y, por cada capability, [hueco del padre,
/// hueco del hijo, derechos, MINT o 0].
fn launch(program: u64, proc_slot: u64, notify: u64, entries: &[[u64; 4]], argument: u64) -> u64 {
    let mut words = [0u64; MAX_WORDS];
    words[0] = proc_slot;
    words[1] = notify;
    words[2] = entries.len() as u64;
    for (index, entry) in entries.iter().enumerate() {
        let first = FB_SPAWN_HEADER_WORDS as usize + index * FB_SPAWN_ENTRY_WORDS as usize;
        words[first..first + 4].copy_from_slice(entry);
    }
    spawn(program, &words, argument)
}

/// Lo que llegó al endpoint propio: motivos de señal juntos y mensajes.
struct Seen {
    reasons: u64,
    count: usize,
    badges: [u64; 4],
    firsts: [u64; 4],
}

/// Recibe hasta tener al menos esos motivos y esos mensajes.
fn wait(step: u64, reasons: u64, messages: usize) -> Seen {
    let mut seen = Seen { reasons: 0, count: 0, badges: [0; 4], firsts: [0; 4] };
    while seen.reasons & reasons != reasons || seen.count < messages {
        let message = recv(CAP_HOME);
        if message.status != 0 {
            fail(step, message.status);
        }
        if message.kind == FB_MSG_SIGNAL {
            seen.reasons |= message.words[0];
        } else {
            if seen.count == seen.badges.len() {
                fail(step, 0xee);
            }
            seen.badges[seen.count] = message.badge;
            seen.firsts[seen.count] = message.words[0];
            seen.count += 1;
        }
    }
    seen
}

/// Como `wait`, sin nada más que lo pedido.
fn wait_exactly(step: u64, reasons: u64, messages: usize) -> Seen {
    let seen = wait(step, reasons, messages);
    if seen.reasons != reasons {
        fail(step, seen.reasons);
    }
    if seen.count != messages {
        fail(step, 0xed);
    }
    seen
}

fn status_is(step: u64, cap: u64, kind: u64, value: u64) {
    let (status, got_kind, got_value) = proc_status(cap);
    expect(step, status, 0);
    expect(step, got_kind, kind);
    if got_value != value {
        fail(step, 0xec);
    }
}

fn badge_live(badge: u64) -> u64 {
    syscall3(FB_SYS_BADGE_LIVE, CAP_HOME, badge, 0)
}

/// Lanzar sin autoridad o con una petición mal hecha no crea nada.
fn refusals() {
    // Un endpoint, un hueco vacío o un Program sin Send no lanzan nada.
    expect(10, launch(CAP_HOME, CHILD, NONE, &[], 0), FB_ERR_CAP);
    expect(11, launch(EMPTY, CHILD, NONE, &[], 0), FB_ERR_CAP);
    sys_ok(12, FB_SYS_CAP_DERIVE, CAP_EXIT, SPARE, 0);
    expect(13, launch(SPARE, CHILD, NONE, &[], 0), FB_ERR_CAP);
    sys_ok(14, FB_SYS_CAP_DELETE, SPARE, 0, 0);
    // Peticiones mal hechas.
    expect(15, launch(CAP_EXIT, CAP_HOME, NONE, &[], 0), FB_ERR_INVALID);
    expect(16, launch(CAP_EXIT, 16, NONE, &[], 0), FB_ERR_INVALID);
    expect(17, syscall3(FB_SYS_SPAWN, CAP_EXIT, 0, 0), FB_ERR_FAULT);
    let mut words = [0u64; MAX_WORDS];
    words[0] = CHILD;
    words[1] = NONE;
    words[2] = FB_CAP_SLOTS + 1;
    expect(18, spawn(CAP_EXIT, &words, 0), FB_ERR_INVALID);
    expect(19, launch(CAP_EXIT, CHILD, NONE, &[[CAP_HOME, 0, SEND, 0], [CAP_HOME, 0, SEND, 0]], 0), FB_ERR_INVALID);
    expect(20, launch(CAP_EXIT, CHILD, NONE, &[[CAP_HOME, 0, SEND, 2]], 0), FB_ERR_INVALID);
    expect(21, launch(CAP_EXIT, CHILD, NONE, &[[CAP_HOME, 0, 8, 0]], 0), FB_ERR_INVALID);
    expect(22, launch(CAP_EXIT, CHILD, NONE, &[[CAP_HOME, 16, SEND, 0]], 0), FB_ERR_INVALID);
    // Avisar a un endpoint sin poder recibir de él.
    sys_ok(23, FB_SYS_CAP_DERIVE, CAP_HOME, SPARE, SEND);
    expect(24, launch(CAP_EXIT, CHILD, SPARE, &[], 0), FB_ERR_CAP);
    // Dar más derechos de los que se tienen, o una marca nueva sin Grant.
    expect(25, launch(CAP_EXIT, CHILD, NONE, &[[SPARE, 0, SEND | RECV, 0]], 0), FB_ERR_CAP);
    expect(26, launch(CAP_EXIT, CHILD, NONE, &[[SPARE, 0, SEND, MINT]], 0), FB_ERR_CAP);
    expect(27, launch(CAP_EXIT, CHILD, NONE, &[[CAP_HOME, 0, SEND, 0], [CAP_HOME, 1, SEND | GRANT, MINT], [EMPTY, 2, SEND, 0]], 0), FB_ERR_CAP);
    // Una marca nueva solo se saca de un endpoint.
    expect(28, launch(CAP_EXIT, CHILD, NONE, &[[CAP_EXIT, 0, SEND, MINT]], 0), FB_ERR_CAP);
    sys_ok(29, FB_SYS_CAP_DELETE, SPARE, 0, 0);
    // Ninguno dejó la capability del hijo.
    expect(30, proc_status(CHILD).0, FB_ERR_CAP);
}

/// Dos hijos con una marca nueva cada uno: el servidor (aquí, el
/// lanzador) los distingue, y al morir llegan el aviso del hijo y el de la
/// marca.
fn talkers() -> [u64; 2] {
    let mut badges = [0u64; 2];
    for index in 0..2u64 {
        let step = 40 + index * 8;
        expect(step, launch(CAP_SELF, CHILD, CAP_HOME, &[[CAP_HOME, CAP_TALK, SEND, MINT]], MODE_TALK), 0);
        let seen = wait_exactly(step + 1, FB_SIGNAL_CHILD | FB_SIGNAL_GONE, 1);
        let badge = seen.badges[0];
        expect(step + 2, seen.firsts[0], TALK_WORD);
        if badge == 0 || (index == 1 && badge == badges[0]) {
            fail(step + 3, badge);
        }
        status_is(step + 4, CHILD, FB_PROC_EXITED, 0);
        sys_ok(step + 5, FB_SYS_CAP_DELETE, CHILD, 0, 0);
        expect(step + 6, badge_live(badge), 0);
        badges[index as usize] = badge;
    }
    badges
}

/// Matar a un hijo, con la capability y con una copia sin Send.
fn killing() {
    expect(60, launch(CAP_SELF, CHILD, CAP_HOME, &[], MODE_SLEEP), 0);
    expect(61, proc_status(CHILD).0, FB_ERR_BUSY);
    sys_ok(62, FB_SYS_CAP_DERIVE, CHILD, SPARE, RECV);
    expect(63, proc_kill(SPARE), FB_ERR_CAP);
    expect(64, proc_status(SPARE).0, FB_ERR_BUSY);
    expect(65, proc_kill(CHILD), 0);
    wait_exactly(66, FB_SIGNAL_CHILD, 0);
    status_is(67, CHILD, FB_PROC_KILLED, 0);
    // El zombi sigue mientras una copia lo nombre.
    sys_ok(68, FB_SYS_CAP_DELETE, CHILD, 0, 0);
    status_is(69, SPARE, FB_PROC_KILLED, 0);
    sys_ok(70, FB_SYS_CAP_DELETE, SPARE, 0, 0);
    expect(71, proc_kill(CHILD), FB_ERR_CAP);

    // Uno que falla.
    expect(72, launch(CAP_SELF, CHILD, CAP_HOME, &[], MODE_FAULT), 0);
    wait_exactly(73, FB_SIGNAL_CHILD, 0);
    status_is(74, CHILD, FB_PROC_FAULTED, STORE_PAGE_FAULT);
    // Matar a un muerto no hace nada.
    expect(75, proc_kill(CHILD), 0);
    status_is(76, CHILD, FB_PROC_FAULTED, STORE_PAGE_FAULT);
    sys_ok(77, FB_SYS_CAP_DELETE, CHILD, 0, 0);
}

/// Cada zombi ocupa un registro hasta que se suelta su capability.
fn zombies() {
    let records = 4u64;
    for slot in CHILD..CHILD + records {
        expect(80, launch(CAP_EXIT, slot, CAP_HOME, &[], slot), 0);
        wait_exactly(81, FB_SIGNAL_CHILD, 0);
    }
    expect(82, launch(CAP_EXIT, CHILD + records, CAP_HOME, &[], 0), FB_ERR_BUSY);
    for slot in CHILD..CHILD + records {
        status_is(83, slot, FB_PROC_EXITED, slot);
    }
    sys_ok(84, FB_SYS_CAP_DELETE, CHILD, 0, 0);
    expect(85, launch(CAP_EXIT, CHILD, CAP_HOME, &[], 0x55), 0);
    wait_exactly(86, FB_SIGNAL_CHILD, 0);
    status_is(87, CHILD, FB_PROC_EXITED, 0x55);
    for slot in CHILD..CHILD + records {
        sys_ok(88, FB_SYS_CAP_DELETE, slot, 0, 0);
    }
}

/// Un hijo lanza un nieto con una marca sacada de la suya y sale sin
/// esperarlo: el nieto sigue vivo y habla después.
fn grandchild(earlier: [u64; 2]) {
    let entries = [[CAP_HOME, CAP_TALK, SEND | GRANT, MINT], [CAP_SELF, CAP_EXIT, SEND, 0]];
    expect(90, launch(CAP_SELF, CHILD, CAP_HOME, &entries, MODE_PARENT), 0);
    let seen = wait(91, FB_SIGNAL_CHILD, 2);
    status_is(92, CHILD, FB_PROC_EXITED, 0);
    sys_ok(93, FB_SYS_CAP_DELETE, CHILD, 0, 0);
    let (mut parent, mut grand) = (0u64, 0u64);
    for index in 0..2 {
        match seen.firsts[index] {
            PARENT_WORD => parent = seen.badges[index],
            GRAND_WORD => grand = seen.badges[index],
            other => fail(94, other),
        }
    }
    if parent == 0 || grand == 0 || parent == grand {
        fail(95, 0);
    }
    for badge in earlier {
        if badge == parent || badge == grand {
            fail(96, badge);
        }
    }
    // Los dos acaban muriendo, y con ellos sus marcas.
    while badge_live(parent) != 0 || badge_live(grand) != 0 {
        let more = wait(97, FB_SIGNAL_GONE, 0);
        if more.reasons & !(FB_SIGNAL_GONE | FB_SIGNAL_CHILD) != 0 || more.count != 0 {
            fail(98, more.reasons);
        }
    }
}

fn tests() -> ! {
    // Un hijo que sale con su argumento.
    expect(1, launch(CAP_EXIT, CHILD, CAP_HOME, &[], 42), 0);
    wait_exactly(2, FB_SIGNAL_CHILD, 0);
    status_is(3, CHILD, FB_PROC_EXITED, 42);
    sys_ok(4, FB_SYS_CAP_DELETE, CHILD, 0, 0);
    expect(5, proc_status(CHILD).0, FB_ERR_CAP);
    refusals();
    let badges = talkers();
    killing();
    zombies();
    grandchild(badges);
    exit(0)
}

fn files(holders: u64) -> ! {
    let entries = [[CAP_FS, 0, SEND, MINT], [CAP_DATA, 1, SEND | RECV, 0]];
    // Formatea y crea "hold".
    expect(1, launch(CAP_EXIT, CHILD, CAP_HOME, &entries, 5), 0);
    wait_exactly(2, FB_SIGNAL_CHILD, 0);
    status_is(3, CHILD, FB_PROC_EXITED, 0);
    sys_ok(4, FB_SYS_CAP_DELETE, CHILD, 0, 0);
    let holder = 0x20 | FB_FS_MAX_OPEN << 16;
    let entries = [[CAP_FS, 0, SEND, MINT], [CAP_DATA, 1, SEND | RECV, 0], [CAP_CONSOLE, 2, SEND, 0]];
    for round in 0..holders {
        let step = 8 + round * 4;
        expect(step, launch(CAP_EXIT, CHILD, CAP_HOME, &entries, holder), 0);
        wait_exactly(step + 1, FB_SIGNAL_CHILD, 0);
        // Abrió sus 16: ni compartió fila con otro ni encontró una llena.
        status_is(step + 2, CHILD, FB_PROC_EXITED, 0);
        sys_ok(step + 3, FB_SYS_CAP_DELETE, CHILD, 0, 0);
    }
    exit(0)
}

fn bench(rounds: u64) -> ! {
    let begin = rdtime();
    for _ in 0..rounds {
        if launch(CAP_EXIT, CHILD, CAP_HOME, &[], 0) != 0 {
            fail(1, 0);
        }
        loop {
            let message = recv(CAP_HOME);
            if message.status == 0 && message.kind == FB_MSG_SIGNAL && message.words[0] & FB_SIGNAL_CHILD != 0 {
                break;
            }
        }
        if proc_status(CHILD).0 != 0 {
            fail(2, 0);
        }
        if syscall3(FB_SYS_CAP_DELETE, CHILD, 0, 0) != 0 {
            fail(3, 0);
        }
    }
    exit(rdtime() - begin)
}

#[no_mangle]
#[link_section = ".text.entry"]
pub extern "C" fn _start(argument: u64) -> ! {
    let data = argument >> 8;
    match argument & 0xff {
        MODE_TESTS => tests(),
        MODE_TALK => {
            expect(1, send(CAP_TALK, [TALK_WORD, 0, 0, 0]), 0);
            exit(0)
        }
        MODE_SLEEP => loop {
            // u64::MAX es «nunca» para el kernel: el instante más lejano válido.
            syscall3(FB_SYS_SLEEP_UNTIL, u64::MAX - 1, 0, 0);
        },
        MODE_PARENT => {
            expect(1, send(CAP_TALK, [PARENT_WORD, 0, 0, 0]), 0);
            expect(2, launch(CAP_EXIT, CHILD, NONE, &[[CAP_TALK, CAP_TALK, SEND, MINT]], MODE_LATE_TALK), 0);
            exit(0)
        }
        MODE_LATE_TALK => {
            // 10 ms: su padre ya habrá salido.
            syscall3(FB_SYS_SLEEP_UNTIL, rdtime() + 100_000, 0, 0);
            expect(1, send(CAP_TALK, [GRAND_WORD, 0, 0, 0]), 0);
            exit(0)
        }
        MODE_FILES => files(data),
        MODE_BENCH => bench(data),
        MODE_FAULT => {
            unsafe { write_volatile(0 as *mut u64, 0x41) };
            fail(1, 0)
        }
        MODE_ABANDON => {
            expect(1, launch(CAP_EXIT, CHILD, CAP_HOME, &[], 9), 0);
            wait_exactly(2, FB_SIGNAL_CHILD, 0);
            status_is(3, CHILD, FB_PROC_EXITED, 9);
            exit(0)
        }
        other => fail(0xfd, other),
    }
}

#[panic_handler]
fn panic(_: &PanicInfo) -> ! {
    exit(0xfb)
}
