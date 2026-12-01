// SPDX-License-Identifier: GPL-3.0-or-later
//! Autopruebas de capabilities, IPC y del servicio de consola en modo usuario.

const abi = @import("abi.zig").c;
const process = @import("process.zig");
const selftest_user = @import("selftest_user.zig");
const syscall = @import("syscall.zig");
const thread = @import("thread.zig");
const uart = @import("uart.zig");

const Grant = process.Grant;

const send: u64 = abi.FB_RIGHT_SEND;
const recv: u64 = abi.FB_RIGHT_RECV;
const grant: u64 = abi.FB_RIGHT_GRANT;

/// Vacía un hueco como el kernel (Cap_Core.Delete_Noting), sin avisar a
/// nadie: el estado y el endpoint que habría que avisar.
pub fn deleteNoting(proc: u64, slot: u64) [2]u64 {
    var status: u64 = abi.FB_CAP_INVALID;
    var gone: u64 = abi.FB_CAP_NO_OBJECT;
    abi.fb_cap_delete_noting(proc, slot, &status, &gone);
    return .{ status, gone };
}

/// Vacía la tabla de un proceso hueco a hueco, sin avisar. Devuelve los
/// endpoints que habría que avisar, un bit por endpoint.
pub fn clearNoting(proc: u64) u64 {
    var notices: u64 = 0;
    var slot: u64 = 0;
    while (slot < abi.FB_CAP_SLOTS) : (slot += 1) {
        const result = deleteNoting(proc, slot);
        if (result[0] != abi.FB_CAP_OK and result[0] != abi.FB_CAP_DENIED) @panic("no se pudo vaciar un hueco");
        if (result[1] != abi.FB_CAP_NO_OBJECT) notices |= @as(u64, 1) << @intCast(result[1]);
    }
    return notices;
}

pub fn passed(name: []const u8) void {
    uart.print("[ok] ");
    uart.print(name);
    uart.print("\n");
}

pub fn endpoint(slot: u64, object: u64, rights: u64) Grant {
    return .{ .slot = slot, .kind = abi.FB_CAP_ENDPOINT, .object = object, .rights = rights };
}

/// Un endpoint con marca: quien recibe por él sabe que viene de este proceso.
pub fn badged(slot: u64, object: u64, rights: u64, badge: u64) Grant {
    return .{ .slot = slot, .kind = abi.FB_CAP_ENDPOINT, .object = object, .rights = rights, .badge = badge };
}

pub fn console(slot: u64) Grant {
    return .{ .slot = slot, .kind = abi.FB_CAP_CONSOLE, .object = 0, .rights = send };
}

pub fn start(program: process.Program, argument: u64, grants: []const Grant) u64 {
    return process.spawnWith(program, argument, grants) orelse @panic("no se pudo crear el proceso");
}

pub fn waitBlocked(id: u64) void {
    while (thread.state(id) != abi.FB_THREAD_BLOCKED) {
        if (!thread.isAlive(id)) {
            const result = process.resultOf(id);
            uart.print("tipo: ");
            uart.print(@tagName(result.kind));
            uart.print(", valor: ");
            uart.printHex(result.value);
            uart.print(", direccion: ");
            uart.printHex(result.address);
            uart.print("\n");
            @panic("el proceso murio antes de bloquearse");
        }
        thread.yield();
    }
}

pub fn expectExit(id: u64, program: process.Program, code: u64) void {
    while (thread.isAlive(id)) thread.yield();
    const result = process.resultOf(id);
    if (result.kind != .exited or result.value != code) {
        uart.print("programa: ");
        uart.print(@tagName(program));
        uart.print(", tipo: ");
        uart.print(@tagName(result.kind));
        uart.print(", valor: ");
        uart.printHex(result.value);
        uart.print("\n");
        @panic("un programa de IPC termino de forma inesperada");
    }
}

pub fn run1(program: process.Program, code: u64, grants: []const Grant) void {
    expectExit(start(program, 0, grants), program, code);
}

pub fn expectEqual(actual: u64, expected: u64) void {
    if (actual != expected) @panic("resultado inesperado de capabilities o IPC");
}

fn expectLastWrite(expected: []const u8) void {
    const actual = syscall.lastWrite();
    if (actual.len != expected.len) @panic("el servicio no escribio lo esperado");
    for (expected, actual) |wanted, byte| {
        if (wanted != byte) @panic("el servicio no escribio lo esperado");
    }
}

fn testCapabilityGate() void {
    const kind = abi.FB_CAP_ENDPOINT;
    const ok = abi.FB_CAP_OK;
    const invalid = abi.FB_CAP_INVALID;
    const denied = abi.FB_CAP_DENIED;
    const occupied = abi.FB_CAP_OCCUPIED;
    const none = abi.FB_CAP_NO_OBJECT;

    expectEqual(abi.fb_cap_grant(0, 0, kind, 0, send), invalid);
    expectEqual(abi.fb_cap_grant(5, 0, kind, 0, send), invalid);
    expectEqual(abi.fb_cap_grant(1, 16, kind, 0, send), invalid);
    expectEqual(abi.fb_cap_grant(1, 0, 0, 0, send), invalid);
    expectEqual(abi.fb_cap_grant(1, 0, abi.FB_CAP_PROCESS + 1, 0, send), invalid);
    expectEqual(abi.fb_cap_grant(1, 0, kind, 4, send), invalid);
    expectEqual(abi.fb_cap_grant(1, 0, kind, 0, 8), invalid);

    expectEqual(abi.fb_cap_grant(1, 0, kind, 2, send), ok);
    expectEqual(abi.fb_cap_grant(1, 0, kind, 2, send), occupied);

    expectEqual(abi.fb_cap_check(1, 0, kind, send), 2);
    expectEqual(abi.fb_cap_check(1, 0, kind, recv), none);
    expectEqual(abi.fb_cap_check(1, 0, abi.FB_CAP_CONSOLE, send), none);
    expectEqual(abi.fb_cap_check(1, 1, kind, send), none);
    expectEqual(abi.fb_cap_check(0, 0, kind, send), none);
    expectEqual(abi.fb_cap_check(1, 16, kind, send), none);
    expectEqual(abi.fb_cap_check(2, 0, kind, send), none);

    expectEqual(abi.fb_cap_derive(1, 0, 1, send | recv), denied);
    expectEqual(abi.fb_cap_derive(1, 0, 1, send), ok);
    expectEqual(abi.fb_cap_derive(1, 0, 1, send), occupied);
    expectEqual(abi.fb_cap_derive(1, 5, 2, send), denied);
    expectEqual(abi.fb_cap_derive(1, 0, 2, 8), invalid);

    expectEqual(abi.fb_cap_transfer(1, 0, 2, 3), ok);
    expectEqual(abi.fb_cap_check(2, 3, kind, send), 2);
    expectEqual(abi.fb_cap_check(2, 3, kind, recv), none);
    expectEqual(abi.fb_cap_transfer(1, 0, 2, 3), occupied);
    expectEqual(abi.fb_cap_transfer(1, 7, 2, 4), denied);
    expectEqual(abi.fb_cap_transfer(0, 0, 2, 4), invalid);

    expectEqual(deleteNoting(1, 1)[0], ok);
    expectEqual(deleteNoting(1, 1)[0], denied);
    expectEqual(deleteNoting(0, 0)[0], invalid);
    expectEqual(deleteNoting(5, 0)[0], invalid);
    expectEqual(deleteNoting(1, 16)[0], invalid);
    // Sin marcas no hay a quién avisar.
    expectEqual(clearNoting(1), 0);
    expectEqual(clearNoting(2), 0);
    expectEqual(abi.fb_cap_held(1, 0), 0);
    expectEqual(abi.fb_cap_held(2, 3), 0);
    passed("las capabilities rechazan peticiones invalidas");
}

/// Las marcas solo las pone el kernel: derivar y ceder las conservan, y
/// derivar no puede quitarlas.
fn testBadges() void {
    const kind = abi.FB_CAP_ENDPOINT;
    const ok = abi.FB_CAP_OK;
    const badge: u64 = 0x3ad9_e000_0000_0039;

    expectEqual(abi.fb_cap_grant_badged(1, 0, kind, 0, 8, badge), abi.FB_CAP_INVALID);
    // Las marcas desde FB_BADGE_MINTED_FIRST son de Mint (Hito 41).
    expectEqual(abi.fb_cap_grant_badged(1, 0, kind, 0, send, abi.FB_BADGE_MINTED_FIRST), abi.FB_CAP_INVALID);
    expectEqual(abi.fb_cap_grant_badged(1, 0, kind, 0, send, 0xffff_ffff_ffff_ffff), abi.FB_CAP_INVALID);
    expectEqual(abi.fb_cap_grant_badged(1, 0, kind, 2, send | grant, badge), ok);
    expectEqual(abi.fb_cap_grant_badged(1, 0, kind, 2, send, 7), abi.FB_CAP_OCCUPIED);
    expectEqual(abi.fb_cap_badge(1, 0), badge);
    expectEqual(abi.fb_cap_grant(1, 1, kind, 2, send), ok);
    expectEqual(abi.fb_cap_badge(1, 1), 0);
    expectEqual(abi.fb_cap_badge(1, 2), 0);
    expectEqual(abi.fb_cap_badge(0, 0), 0);
    expectEqual(abi.fb_cap_badge(5, 0), 0);
    expectEqual(abi.fb_cap_badge(1, 16), 0);

    expectEqual(abi.fb_cap_derive(1, 0, 2, send), ok);
    expectEqual(abi.fb_cap_badge(1, 2), badge);
    expectEqual(abi.fb_cap_transfer(1, 2, 2, 5), ok);
    expectEqual(abi.fb_cap_badge(2, 5), badge);
    expectEqual(abi.fb_cap_check(2, 5, kind, send), 2);
    expectEqual(abi.fb_cap_transfer(1, 1, 2, 6), ok);
    expectEqual(abi.fb_cap_badge(2, 6), 0);

    // Borrar y volver a conceder sin marca: no queda nada de la anterior.
    // La copia cedida (2, 5) sigue viva: borrar el original no avisa.
    expectEqual(deleteNoting(1, 0)[1], abi.FB_CAP_NO_OBJECT);
    expectEqual(abi.fb_cap_badge_live(2, badge), 1);
    expectEqual(abi.fb_cap_badge(1, 0), 0);
    expectEqual(abi.fb_cap_grant(1, 0, kind, 2, send), ok);
    expectEqual(abi.fb_cap_badge(1, 0), 0);

    expectEqual(clearNoting(1), 0);
    // La última con la marca: avisa al endpoint 2, y a ningún otro.
    expectEqual(clearNoting(2), 1 << 2);
    expectEqual(abi.fb_cap_badge_live(2, badge), 0);
    expectEqual(abi.fb_cap_badge(2, 5), 0);
    passed("las marcas de las capabilities solo las pone el kernel y derivar o ceder las conserva");
}

/// Una capability del modelo de testNotices.
const ModelCap = struct { kind: u64 = 0, object: u64 = 0, badge: u64 = 0 };
const procs = 4;
const slots = abi.FB_CAP_SLOTS;

fn modelLive(model: *const [procs][slots]ModelCap, object: u64, badge: u64) bool {
    for (model) |row| {
        for (row) |c| {
            if (c.kind == abi.FB_CAP_ENDPOINT and c.object == object and c.badge == badge) return true;
        }
    }
    return false;
}

/// Avisos de clientes idos (Hito 40): 6000 operaciones al azar sobre las
/// capabilities de los 4 procesos (conceder con o sin marca, derivar,
/// ceder, vaciar), comprobadas tras cada paso contra un modelo escrito
/// aparte. Vaciar un hueco avisa a su endpoint justo cuando era la última
/// capability con su marca hacia él; Badge_Live dice lo mismo que el
/// modelo; y, en toda la secuencia, cada marca viva que deja de estarlo lo
/// hace en un paso que avisó a su endpoint.
fn testNotices() void {
    var proc: u64 = 1;
    while (proc <= procs) : (proc += 1) {
        var slot: u64 = 0;
        while (slot < slots) : (slot += 1) {
            if (abi.fb_cap_held(proc, slot) != 0) @panic("la prueba de avisos necesita las tablas vacias");
        }
    }
    const badges = [_]u64{ 0, 1, 2, 0x40_0000, abi.FB_BADGE_MINTED_FIRST - 1 };
    var model = [_][slots]ModelCap{[_]ModelCap{.{}} ** slots} ** procs;
    var seed: u64 = 0x40_5eed_0000_0040;
    var notices: u64 = 0;
    var silent_deletes: u64 = 0;
    var kept_by_copy: u64 = 0;
    var round: u64 = 0;
    while (round < 6000) : (round += 1) {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        const random = seed >> 24;
        const p = random % procs;
        const s = (random >> 4) % slots;
        const q = (random >> 8) % procs;
        const t = (random >> 12) % slots;
        const object = (random >> 16) % 4;
        const badge = badges[(random >> 20) % badges.len];
        // Vivas antes del paso, para comprobar que ninguna muere sin aviso.
        var live_before: [4][badges.len]bool = undefined;
        for (0..4) |o| {
            for (badges, 0..) |b, i| live_before[o][i] = modelLive(&model, o, b);
        }
        var notice: u64 = abi.FB_CAP_NO_OBJECT;
        switch ((random >> 24) % 4) {
            0 => {
                // Conceder (solo el kernel): un endpoint o una consola.
                const kind: u64 = if ((random >> 28) % 4 == 0) abi.FB_CAP_CONSOLE else abi.FB_CAP_ENDPOINT;
                const status = abi.fb_cap_grant_badged(p + 1, s, kind, object, send, badge);
                const expected: u64 = if (model[p][s].kind != 0) abi.FB_CAP_OCCUPIED else abi.FB_CAP_OK;
                expectEqual(status, expected);
                if (status == abi.FB_CAP_OK) model[p][s] = .{ .kind = kind, .object = object, .badge = badge };
            },
            1 => {
                const status = abi.fb_cap_derive(p + 1, s, t, send);
                const expected: u64 = if (model[p][s].kind == 0) abi.FB_CAP_DENIED else if (model[p][t].kind != 0) abi.FB_CAP_OCCUPIED else abi.FB_CAP_OK;
                expectEqual(status, expected);
                if (status == abi.FB_CAP_OK) model[p][t] = model[p][s];
            },
            2 => {
                const status = abi.fb_cap_transfer(p + 1, s, q + 1, t);
                const expected: u64 = if (model[p][s].kind == 0) abi.FB_CAP_DENIED else if (model[q][t].kind != 0) abi.FB_CAP_OCCUPIED else abi.FB_CAP_OK;
                expectEqual(status, expected);
                if (status == abi.FB_CAP_OK) model[q][t] = model[p][s];
            },
            else => {
                const removed = model[p][s];
                const result = deleteNoting(p + 1, s);
                expectEqual(result[0], if (removed.kind == 0) abi.FB_CAP_DENIED else abi.FB_CAP_OK);
                model[p][s] = .{};
                const dies = removed.kind == abi.FB_CAP_ENDPOINT and removed.badge != 0 and
                    !modelLive(&model, removed.object, removed.badge);
                expectEqual(result[1], if (dies) removed.object else abi.FB_CAP_NO_OBJECT);
                notice = result[1];
                if (dies) notices += 1;
                if (removed.kind != 0 and !dies) {
                    if (removed.kind == abi.FB_CAP_ENDPOINT and removed.badge != 0) kept_by_copy += 1 else silent_deletes += 1;
                }
            },
        }
        // Lo vivo coincide con el modelo, y ninguna marca muere sin aviso.
        for (0..4) |o| {
            for (badges, 0..) |b, i| {
                const live = modelLive(&model, o, b);
                expectEqual(abi.fb_cap_badge_live(o, b), @intFromBool(live));
                if (b != 0 and live_before[o][i] and !live and notice != o) @panic("una marca murio sin aviso");
            }
        }
        expectEqual(abi.fb_cap_badge_live(4, 1), 0);
        expectEqual(abi.fb_cap_badges_ok(), 1);
    }
    proc = 1;
    while (proc <= procs) : (proc += 1) _ = clearNoting(proc);
    if (notices < 50 or silent_deletes < 50 or kept_by_copy < 50) {
        uart.print("avisos ");
        uart.printDecimal(notices);
        uart.print(", sin marca ");
        uart.printDecimal(silent_deletes);
        uart.print(", con copia viva ");
        uart.printDecimal(kept_by_copy);
        uart.print("\n");
        @panic("la secuencia de avisos no ejercito todos los casos");
    }
    passed("6000 operaciones con capabilities al azar: vaciar un hueco avisa a su endpoint justo cuando muere la ultima capability con su marca, y ninguna marca muere sin aviso");
}

/// Una capability del modelo de testMints, con sus derechos.
const RightsCap = struct { kind: u64 = 0, object: u64 = 0, badge: u64 = 0, rights: u64 = 0 };

fn rightsLive(model: *const [procs][slots]RightsCap, object: u64, badge: u64) bool {
    for (model) |row| {
        for (row) |c| {
            if (c.kind == abi.FB_CAP_ENDPOINT and c.object == object and c.badge == badge) return true;
        }
    }
    return false;
}

/// Derive, Give y Mint rechazan pedir un derecho que el origen no tiene.
fn rightsWithin(rights: u64, source: u64) bool {
    return rights & ~source == 0;
}

/// Hito 41: 6000 operaciones al azar con derechos, copias entre procesos
/// (Give) y marcas nuevas (Mint), comprobadas contra un modelo. Cada marca
/// nueva es el contador, mayor que toda marca que haya existido; el
/// contador solo sube con Mint; toda marca queda por debajo de él.
fn testMints() void {
    var proc: u64 = 1;
    while (proc <= procs) : (proc += 1) {
        var slot: u64 = 0;
        while (slot < slots) : (slot += 1) {
            if (abi.fb_cap_held(proc, slot) != 0) @panic("la prueba de marcas nuevas necesita las tablas vacias");
        }
    }
    const kernel_badges = [_]u64{ 0, 7, 0x41_0000, abi.FB_BADGE_MINTED_FIRST - 1 };
    var model = [_][slots]RightsCap{[_]RightsCap{.{}} ** slots} ** procs;
    // Las últimas marcas nuevas, para preguntar si siguen vivas.
    var recent = [_][2]u64{.{ 0, 0 }} ** 8;
    var seed: u64 = 0x41_5eed_0000_0041;
    var highest: u64 = abi.FB_BADGE_MINTED_FIRST - 1;
    var minted: u64 = 0;
    var mint_refused: u64 = 0;
    var given: u64 = 0;
    var give_refused: u64 = 0;
    var minted_died: u64 = 0;
    var round: u64 = 0;
    while (round < 6000) : (round += 1) {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        const random = seed >> 24;
        const p = random % procs;
        const s = (random >> 4) % slots;
        const q = (random >> 8) % procs;
        const t = (random >> 12) % slots;
        const object = (random >> 16) % 4;
        const badge = kernel_badges[(random >> 20) % kernel_badges.len];
        const source = model[p][s];
        // Casi siempre derechos que el origen tiene; a veces, cualquiera.
        const any_rights = (random >> 28) & 7;
        const rights = if ((random >> 32) % 4 == 0) any_rights else any_rights & source.rights;
        const next_before = abi.fb_cap_next_badge();
        var minting = false;
        switch ((random >> 24) % 5) {
            0 => {
                const kind: u64 = if ((random >> 31) % 4 == 0) abi.FB_CAP_CONSOLE else abi.FB_CAP_ENDPOINT;
                const granted: u64 = if ((random >> 33) % 2 == 0) send | recv | grant else any_rights;
                const status = abi.fb_cap_grant_badged(p + 1, s, kind, object, granted, badge);
                expectEqual(status, if (model[p][s].kind != 0) abi.FB_CAP_OCCUPIED else abi.FB_CAP_OK);
                if (status == abi.FB_CAP_OK) model[p][s] = .{ .kind = kind, .object = object, .badge = badge, .rights = granted };
            },
            1 => {
                const status = abi.fb_cap_derive(p + 1, s, t, rights);
                const expected: u64 = if (source.kind == 0 or !rightsWithin(rights, source.rights)) abi.FB_CAP_DENIED else if (model[p][t].kind != 0) abi.FB_CAP_OCCUPIED else abi.FB_CAP_OK;
                expectEqual(status, expected);
                if (status == abi.FB_CAP_OK) model[p][t] = .{ .kind = source.kind, .object = source.object, .badge = source.badge, .rights = rights };
            },
            2 => {
                const status = abi.fb_cap_give(p + 1, s, q + 1, t, rights);
                const expected: u64 = if (source.kind == 0 or !rightsWithin(rights, source.rights)) abi.FB_CAP_DENIED else if (model[q][t].kind != 0) abi.FB_CAP_OCCUPIED else abi.FB_CAP_OK;
                expectEqual(status, expected);
                if (status == abi.FB_CAP_OK) {
                    model[q][t] = .{ .kind = source.kind, .object = source.object, .badge = source.badge, .rights = rights };
                    given += 1;
                } else give_refused += 1;
            },
            3 => {
                minting = true;
                var status: u64 = abi.FB_CAP_INVALID;
                var new_badge: u64 = 1;
                abi.fb_cap_mint(p + 1, s, q + 1, t, rights, &status, &new_badge);
                const allowed = source.kind == abi.FB_CAP_ENDPOINT and source.rights & grant != 0 and rightsWithin(rights, source.rights);
                const expected: u64 = if (!allowed) abi.FB_CAP_DENIED else if (model[q][t].kind != 0) abi.FB_CAP_OCCUPIED else abi.FB_CAP_OK;
                expectEqual(status, expected);
                if (status == abi.FB_CAP_OK) {
                    // El contador: mayor que toda marca que haya existido.
                    expectEqual(new_badge, next_before);
                    if (new_badge <= highest) @panic("una marca nueva repite una anterior");
                    highest = new_badge;
                    expectEqual(abi.fb_cap_next_badge(), next_before + 1);
                    model[q][t] = .{ .kind = abi.FB_CAP_ENDPOINT, .object = source.object, .badge = new_badge, .rights = rights };
                    recent[minted % recent.len] = .{ source.object, new_badge };
                    minted += 1;
                } else {
                    expectEqual(new_badge, 0);
                    mint_refused += 1;
                }
            },
            else => {
                const result = deleteNoting(p + 1, s);
                expectEqual(result[0], if (source.kind == 0) abi.FB_CAP_DENIED else abi.FB_CAP_OK);
                model[p][s] = .{};
                const dies = source.kind == abi.FB_CAP_ENDPOINT and source.badge != 0 and
                    !rightsLive(&model, source.object, source.badge);
                expectEqual(result[1], if (dies) source.object else abi.FB_CAP_NO_OBJECT);
                if (dies and source.badge >= abi.FB_BADGE_MINTED_FIRST) minted_died += 1;
            },
        }
        // Solo Mint mueve el contador, y ninguna marca llega a él.
        if (!minting) expectEqual(abi.fb_cap_next_badge(), next_before);
        expectEqual(abi.fb_cap_badges_ok(), 1);
        for (recent) |entry| {
            if (entry[1] == 0) continue;
            expectEqual(abi.fb_cap_badge_live(entry[0], entry[1]), @intFromBool(rightsLive(&model, entry[0], entry[1])));
        }
    }
    proc = 1;
    while (proc <= procs) : (proc += 1) _ = clearNoting(proc);
    if (minted < 50 or mint_refused < 50 or given < 100 or give_refused < 50 or minted_died < 50) {
        uart.print("nuevas ");
        uart.printDecimal(minted);
        uart.print(", rechazadas ");
        uart.printDecimal(mint_refused);
        uart.print(", copias ");
        uart.printDecimal(given);
        uart.print(", rechazadas ");
        uart.printDecimal(give_refused);
        uart.print(", nuevas muertas ");
        uart.printDecimal(minted_died);
        uart.print("\n");
        @panic("la secuencia de marcas nuevas no ejercito todos los casos");
    }
    passed("6000 operaciones al azar con derechos, copias a otro proceso y marcas nuevas: cada marca nueva es mayor que todas las anteriores y solo Mint mueve el contador");
}

fn testIpcGate() void {
    const queued = abi.FB_IPC_QUEUED;
    const invalid = abi.FB_IPC_INVALID;

    expectEqual(abi.fb_ipc_send(4, 1), invalid);
    expectEqual(abi.fb_ipc_send(0, 0), invalid);
    expectEqual(abi.fb_ipc_send(0, 8), invalid);

    expectEqual(abi.fb_ipc_send(0, 5), queued);
    expectEqual(abi.fb_ipc_send(0, 5), invalid);
    expectEqual(abi.fb_ipc_recv(1, 5), invalid);
    expectEqual(abi.fb_ipc_recv(0, 6), 5);
    expectEqual(abi.fb_ipc_cancel(5), abi.FB_IPC_NOT_WAITING);

    expectEqual(abi.fb_ipc_recv(1, 3), queued);
    expectEqual(abi.fb_ipc_cancel(3), abi.FB_IPC_OK);
    expectEqual(abi.fb_ipc_cancel(3), abi.FB_IPC_NOT_WAITING);
    expectEqual(abi.fb_ipc_cancel(0), abi.FB_IPC_CANCEL_INVALID);

    expectEqual(abi.fb_ipc_send(2, 1), queued);
    expectEqual(abi.fb_ipc_send(2, 2), queued);
    expectEqual(abi.fb_ipc_send(2, 3), queued);
    expectEqual(abi.fb_ipc_cancel(2), abi.FB_IPC_OK);
    expectEqual(abi.fb_ipc_recv(2, 7), 1);
    expectEqual(abi.fb_ipc_recv(2, 7), 3);
    expectEqual(abi.fb_ipc_recv(2, 7), queued);
    expectEqual(abi.fb_ipc_cancel(7), abi.FB_IPC_OK);
    passed("las colas de IPC rechazan peticiones invalidas");
}

fn testNoAuthorityWithoutCapabilities() void {
    run1(.no_caps, 0, &.{});
    passed("sin capabilities un proceso no puede actuar");
}

fn testRightsAreEnforced() void {
    run1(.cap_rights, 0, &.{ endpoint(0, 0, send), console(1) });
    passed("los derechos no se pueden ampliar desde modo usuario");
}

const service_message = "cliente via IPC\n";

/// El cliente no tiene consola: solo puede escribir pidiéndoselo al servicio.
fn testConsoleService() void {
    const server_grants = [_]Grant{ endpoint(0, 0, recv), console(1) };
    const client_grants = [_]Grant{endpoint(0, 0, send)};

    // El servicio llega primero y espera.
    const server = start(.console_server, 0, &server_grants);
    waitBlocked(server);
    const client = start(.console_client, 0, &client_grants);
    expectExit(client, .console_client, 0);
    expectExit(server, .console_server, 0);
    expectLastWrite(service_message);

    // El cliente llega primero y espera.
    const early_client = start(.console_client, 0, &client_grants);
    waitBlocked(early_client);
    const late_server = start(.console_server, 0, &server_grants);
    expectExit(early_client, .console_client, 0);
    expectExit(late_server, .console_server, 0);
    expectLastWrite(service_message);
    passed("servicio de consola por IPC en modo usuario");
}

fn testPingPong() void {
    const pong = start(.pong, 0, &.{ endpoint(0, 1, recv), endpoint(1, 2, send) });
    const ping = start(.ping, 0, &.{ endpoint(0, 1, send), endpoint(1, 2, recv) });
    expectExit(ping, .ping, 0);
    expectExit(pong, .pong, 0);
    passed("mensajes de ida y vuelta entre procesos");
}

fn testCapabilityTransfer() void {
    const grantee = start(.grantee, 0, &.{endpoint(0, 3, recv)});
    waitBlocked(grantee);
    const granter = start(.granter, 0, &.{ endpoint(0, 3, send | grant), console(1) });
    expectExit(granter, .granter, 0);
    expectExit(grantee, .grantee, 0);
    expectLastWrite("capability concedida\n");
    passed("cesion de capabilities por IPC");
}

/// Tres emisores en cola: el receptor debe verlos en orden de llegada.
fn testFifoOrder() void {
    var senders: [3]u64 = undefined;
    for (&senders, 1..) |*id, value| {
        id.* = start(.ipc_sender, value, &.{endpoint(0, 3, send)});
        waitBlocked(id.*);
    }
    const receiver = start(.ipc_fifo_receiver, 0, &.{endpoint(0, 3, recv)});
    expectExit(receiver, .ipc_fifo_receiver, 123);
    for (senders) |id| expectExit(id, .ipc_sender, 0);
    passed("los emisores se atienden en orden de llegada");
}

fn testKillWhileBlocked() void {
    const id = start(.ipc_blocked, 0, &.{endpoint(0, 0, recv)});
    waitBlocked(id);
    process.requestKill(id);
    while (thread.isAlive(id)) thread.yield();
    if (process.resultOf(id).kind != .killed) @panic("el proceso bloqueado no murio");

    // La cola debe haber quedado limpia: el endpoint sigue funcionando.
    testPingPongOnEndpointZero();
    passed("se puede matar a un proceso bloqueado en IPC");
}

fn testPingPongOnEndpointZero() void {
    const server = start(.console_server, 0, &.{ endpoint(0, 0, recv), console(1) });
    const client = start(.console_client, 0, &.{endpoint(0, 0, send)});
    expectExit(client, .console_client, 0);
    expectExit(server, .console_server, 0);
}

fn testCapabilitiesDieWithTheProcess() void {
    // Reutiliza espacios: si las tablas no se vaciaran, no podría volver a concederse.
    for (0..16) |_| {
        run1(.no_caps, 0, &.{});
        run1(.cap_rights, 0, &.{ endpoint(0, 0, send), console(1) });
    }
    passed("las capabilities mueren con su proceso");
}

pub fn run() void {
    testCapabilityGate();
    testBadges();
    testNotices();
    testMints();
    testIpcGate();

    const frames_before = selftest_user.poisonFreeFrames();
    testNoAuthorityWithoutCapabilities();
    testRightsAreEnforced();
    testConsoleService();
    testPingPong();
    testCapabilityTransfer();
    testFifoOrder();
    testKillWhileBlocked();
    testCapabilitiesDieWithTheProcess();
    if (selftest_user.poisonFreeFrames() != frames_before) @panic("el IPC perdio marcos");
    passed("todos los marcos vuelven tras las pruebas de IPC");
}
