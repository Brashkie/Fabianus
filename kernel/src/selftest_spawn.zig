// SPDX-License-Identifier: GPL-3.0-or-later
//! Autopruebas de los procesos que crean procesos (Hito 41). Lo que se
//! prueba desde dentro lo hace tests/spawn_check.rs; aquí se comprueba lo
//! que solo ve el kernel: registros libres, avisos, el contador de marcas y
//! los marcos.

const abi = @import("abi.zig").c;
const ipc = @import("ipc.zig");
const process = @import("process.zig");
const riscv = @import("riscv.zig");
const selftest_user = @import("selftest_user.zig");
const thread = @import("thread.zig");
const timer = @import("timer.zig");
const uart = @import("uart.zig");

const send: u64 = abi.FB_RIGHT_SEND;
const recv: u64 = abi.FB_RIGHT_RECV;
const grant: u64 = abi.FB_RIGHT_GRANT;

/// El endpoint propio del lanzador: ninguna otra prueba lo usa a la vez.
const home: u64 = 3;

// Los modos de tests/spawn_check.rs.
const mode_tests: u64 = 1;
const mode_abandon: u64 = 9;

fn passed(name: []const u8) void {
    uart.print("[ok] ");
    uart.print(name);
    uart.print("\n");
}

fn program(slot: u64, object: u64) process.Grant {
    return .{ .slot = slot, .kind = abi.FB_CAP_PROGRAM, .object = object, .rights = send };
}

/// Espera con las interrupciones encendidas: hijos y nietos corren aparte.
fn waitDone(id: u64) process.Result {
    const limit = timer.now() + 60 * abi.FB_TIMEBASE_HZ;
    riscv.enableInterrupts();
    defer riscv.disableInterrupts();
    while (thread.isAlive(id)) {
        if (timer.now() > limit) @panic("el lanzador no termino");
        thread.yield();
    }
    return process.resultOf(id);
}

fn expectExit(id: u64, what: []const u8) void {
    const result = waitDone(id);
    if (result.kind != .exited or result.value != 0) {
        uart.print(what);
        uart.print(": tipo ");
        uart.print(@tagName(result.kind));
        uart.print(", paso ");
        uart.printDecimal(result.value >> 8);
        uart.print(", estado ");
        uart.printHex(result.value & 0xff);
        uart.print("\n");
        @panic("un lanzador termino mal");
    }
}

/// Un huérfano puede seguir vivo un momento después de su padre.
fn waitRecordsFree() void {
    const limit = timer.now() + 10 * abi.FB_TIMEBASE_HZ;
    riscv.enableInterrupts();
    defer riscv.disableInterrupts();
    while (process.recordsInUse() != 0) {
        if (timer.now() > limit) @panic("quedan registros de procesos ocupados");
        thread.yield();
    }
}

fn expectEqual(actual: u64, expected: u64, what: []const u8) void {
    if (actual != expected) {
        uart.print(what);
        uart.print(": ");
        uart.printDecimal(actual);
        uart.print(" en vez de ");
        uart.printDecimal(expected);
        uart.print("\n");
        @panic("resultado inesperado al crear procesos");
    }
}

fn testLaunches() void {
    const frames_before = selftest_user.poisonFreeFrames();
    const children_before = ipc.childNotices();
    const next_before = abi.fb_cap_next_badge();
    process.setLaunchable(0, .exit_arg);
    process.setLaunchable(1, .spawn_check);
    const launcher = process.spawnWithOn(0, .spawn_check, mode_tests, &.{
        program(1, 0),
        program(2, 1),
        .{ .slot = 3, .kind = abi.FB_CAP_ENDPOINT, .object = home, .rights = send | recv | grant },
    }) orelse @panic("no se pudo crear el lanzador");
    expectExit(launcher, "lanzador");
    waitRecordsFree();
    // Uno que sale, dos que hablan, uno matado, uno que falla, cinco zombis
    // y el padre del nieto; el nieto no pidió aviso.
    expectEqual(ipc.childNotices() - children_before, 11, "avisos de hijos muertos");
    // Dos que hablan, el padre del nieto y el nieto.
    expectEqual(abi.fb_cap_next_badge() - next_before, 4, "marcas nuevas");
    expectEqual(abi.fb_cap_badges_ok(), 1, "marcas bajo el contador");
    ipc.clearSignal(home);
    if (selftest_user.poisonFreeFrames() != frames_before) @panic("los hijos perdieron marcos");
    passed("un proceso lanza hijos: resultado al morir, avisos, sin autoridad no hay hijo, marcas nuevas distintas, matar, fallos, zombis y un nieto que sobrevive a su padre");
}

/// Un padre que muere sin soltar a su hijo zombi lo suelta al morir.
fn testAbandoned() void {
    const frames_before = selftest_user.poisonFreeFrames();
    process.setLaunchable(0, .exit_arg);
    const parent = process.spawnWithOn(0, .spawn_check, mode_abandon, &.{
        program(1, 0),
        .{ .slot = 3, .kind = abi.FB_CAP_ENDPOINT, .object = home, .rights = recv },
    }) orelse @panic("no se pudo crear el padre");
    expectExit(parent, "padre que abandona");
    // Sin esperar: morir vacía sus huecos, y con ellos el zombi.
    expectEqual(process.recordsInUse(), 0, "registros tras morir el padre");
    ipc.clearSignal(home);
    if (selftest_user.poisonFreeFrames() != frames_before) @panic("el zombi perdio marcos");
    passed("un zombi cuyo padre muere sin soltarlo deja libre su registro");
}

pub fn run() void {
    testLaunches();
    testAbandoned();
    process.setLaunchable(0, null);
    process.setLaunchable(1, null);
}
