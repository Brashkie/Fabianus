// SPDX-License-Identifier: GPL-3.0-or-later
//! Autopruebas de las páginas bajo demanda (Hito 44): Demand_Map frente a
//! un modelo aparte, con operaciones al azar. Corre antes de que exista
//! ningún proceso, con el cerrojo global, y deja todas las reservas vacías.

const abi = @import("abi.zig").c;
const kernel_lock = @import("kernel_lock.zig");
const riscv = @import("riscv.zig");
const uart = @import("uart.zig");

const page: u64 = abi.FB_PAGE_SIZE;
const user_base: u64 = abi.FB_USER_BASE;
const user_limit: u64 = abi.FB_USER_LIMIT;
const max_reserves: u64 = abi.FB_DEMAND_MAX_RESERVES;
const max_spaces: u64 = abi.FB_USPACE_MAX;

// Un generador de números al azar reproducible (xorshift64*).
var seed: u64 = 0x44d3_7a2b_19c5_e061;

fn random() u64 {
    seed ^= seed >> 12;
    seed ^= seed << 25;
    seed ^= seed >> 27;
    return seed *% 0x2545_f491_4f6c_dd1d;
}

fn below(limit: u64) u64 {
    return random() % limit;
}

const Range = struct { low: u64, high: u64 };

/// El modelo: las reservas de cada espacio (1 .. max_spaces), como listas.
var model: [max_spaces + 1][max_reserves]Range = undefined;
var counts = [_]u64{0} ** (max_spaces + 1);

const Reason = enum { ok, space, empty, alignment, window, overlap, full };
var reasons = [_]u64{0} ** @typeInfo(Reason).@"enum".fields.len;

fn modelAdd(space: u64, low: u64, high: u64) Reason {
    if (space < 1 or space > max_spaces) return .space;
    if (low >= high) return .empty;
    if (low % page != 0 or high % page != 0) return .alignment;
    if (low < user_base or high > user_limit) return .window;
    for (model[space][0..counts[space]]) |range| {
        if (low < range.high and range.low < high) return .overlap;
    }
    if (counts[space] == max_reserves) return .full;
    model[space][counts[space]] = .{ .low = low, .high = high };
    counts[space] += 1;
    return .ok;
}

fn modelFind(space: u64, va: u64) bool {
    if (space < 1 or space > max_spaces) return false;
    for (model[space][0..counts[space]]) |range| {
        if (va >= range.low and va < range.high) return true;
    }
    return false;
}

/// Un espacio, a veces inválido.
fn someSpace() u64 {
    return switch (below(10)) {
        0 => 0,
        1 => max_spaces + 1 + below(3),
        2 => ~@as(u64, 0) - below(2),
        else => 1 + below(max_spaces),
    };
}

/// Una dirección cerca de algo interesante: el borde de una reserva, de la
/// ventana de usuario o de la aritmética.
fn someAddress(space: u64) u64 {
    const near: u64 = switch (below(6)) {
        0 => user_base,
        1 => user_limit,
        2 => 0,
        3 => user_base + below(64) * page,
        else => blk: {
            const s = if (space >= 1 and space <= max_spaces) space else 1 + below(max_spaces);
            if (counts[s] == 0) break :blk user_base + below(32) * page;
            const range = model[s][below(counts[s])];
            break :blk if (below(2) == 0) range.low else range.high;
        },
    };
    const step: u64 = switch (below(4)) {
        0 => 0,
        1 => below(3) * page,
        2 => 1,
        else => below(page),
    };
    return if (below(2) == 0) near +% step else near -% step;
}

fn fail(what: []const u8, round: u64) noreturn {
    uart.print(what);
    uart.print(" (operacion ");
    uart.printDecimal(round);
    uart.print(")\n");
    @panic("las reservas bajo demanda no hacen lo que dice su especificacion");
}

pub fn run() void {
    const saved = riscv.disableInterruptsSaving();
    defer riscv.restoreInterrupts(saved);
    kernel_lock.enter();
    defer kernel_lock.leave();

    // Sin procesos no hay reservas.
    for (1..max_spaces + 1) |space| {
        if (abi.fb_demand_find(space, abi.FB_USER_STACK_TOP - 8) != 0) fail("una reserva sin proceso", 0);
        abi.fb_demand_clear(space);
    }

    var hits: u64 = 0;
    var round: u64 = 1;
    while (round <= 20000) : (round += 1) {
        const space = someSpace();
        switch (below(8)) {
            0 => {
                abi.fb_demand_clear(space);
                if (space >= 1 and space <= max_spaces) counts[space] = 0;
            },
            1, 2, 3 => {
                const low = someAddress(space);
                const high = if (below(3) == 0) someAddress(space) else low +% below(5) * page;
                const wanted = modelAdd(space, low, high);
                reasons[@intFromEnum(wanted)] += 1;
                const status = abi.fb_demand_add(space, low, high);
                if ((status == abi.FB_DEMAND_OK) != (wanted == .ok)) fail("Add no decide como el modelo", round);
                if (status != abi.FB_DEMAND_OK and status != abi.FB_DEMAND_INVALID) fail("Add da un estado desconocido", round);
            },
            else => {
                const va = someAddress(space);
                const wanted = modelFind(space, va);
                if (wanted) hits += 1;
                if ((abi.fb_demand_find(space, va) == 1) != wanted) fail("Find no decide como el modelo", round);
            },
        }
    }

    for (reasons) |count| {
        if (count == 0) fail("algun motivo de rechazo no aparecio", round);
    }
    if (hits == 0) fail("ninguna direccion cayo en una reserva", round);
    for (1..max_spaces + 1) |space| abi.fb_demand_clear(space);

    uart.print("   reservas aceptadas y motivos de rechazo:");
    for (reasons, 0..) |count, index| {
        uart.print(" ");
        uart.print(@tagName(@as(Reason, @enumFromInt(index))));
        uart.print(" ");
        uart.printDecimal(count);
    }
    uart.print("; direcciones reservadas ");
    uart.printDecimal(hits);
    uart.print("\n[ok] 20000 operaciones al azar sobre las reservas bajo demanda: SPARK y un modelo aparte aceptan, rechazan y encuentran lo mismo\n");
}
