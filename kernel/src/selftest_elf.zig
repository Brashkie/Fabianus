// SPDX-License-Identifier: GPL-3.0-or-later
//! Autopruebas de la comprobación de programas ELF (Hito 42).
//!
//! SPARK demuestra que todo lo que Elf_Check acepta se puede cargar sin
//! peligro; no demuestra que acepte todo lo que debería. Para eso, aquí un
//! modelo aparte, escrito de otra forma (con aritmética de 128 bits, sin
//! miedo a desbordarse), decide lo mismo que la especificación, y miles de
//! cabeceras corrompidas al azar a partir del ELF real tienen que recibir la
//! misma respuesta de los dos. La carga desde un archivo de verdad la
//! prueba tests/exec_check.rs (selftest_fs).

const abi = @import("abi.zig").c;
const std = @import("std");
const uart = @import("uart.zig");

extern const fb_elf_hello_start: u8;
extern const fb_elf_hello_end: u8;

/// El ELF de tests/elf_hello.rs, tal como lo dejó el enlazador.
pub fn elfHello() []const u8 {
    const start = @intFromPtr(&fb_elf_hello_start);
    const bytes: [*]const u8 = @ptrCast(&fb_elf_hello_start);
    return bytes[0 .. @intFromPtr(&fb_elf_hello_end) - start];
}

const header_bytes = abi.FB_ELF_HEADER_BYTES;
const page: u64 = abi.FB_PAGE_SIZE;
const image_base: u64 = abi.FB_ELF_IMAGE_BASE;
const image_limit: u64 = abi.FB_ELF_IMAGE_LIMIT;

fn passed(name: []const u8) void {
    uart.print("[ok] ");
    uart.print(name);
    uart.print("\n");
}

const Header = [header_bytes]u8;

// Las cabeceras no caben en la pila del kernel: van aquí (las pruebas corren
// en un solo hilo).
var check_copy: Header = undefined;
var model_copy: Header = undefined;
var original: Header = undefined;
var working: Header = undefined;

const Checked = struct {
    status: u64,
    segments: [abi.FB_ELF_MAX_SEGMENTS]abi.fb_elf_segment,
    count: u64,
    start: u64,
};

/// Lo que haría el kernel: la primera página, con lo que pase de la
/// longitud a cero.
fn check(header: *const Header, length: u64) Checked {
    check_copy = header.*;
    if (length < header_bytes) @memset(check_copy[@intCast(length)..], 0);
    var result: Checked = .{ .status = 99, .segments = undefined, .count = 99, .start = 0 };
    abi.fb_elf_check(&check_copy, length, &result.segments, &result.count, &result.start, &result.status);
    return result;
}

// ---------------------------------------------------------------------------
// El modelo.

const Reason = enum { ok, length, ident, kind, table, banned, flags, too_many, window, sizes, file, alignment, overlap, empty, entry };

const Model = struct {
    reason: Reason,
    segments: [abi.FB_ELF_MAX_SEGMENTS]abi.fb_elf_segment = undefined,
    count: u64 = 0,
    start: u64 = 0,
};

fn le(header: *const Header, at: u128, size: u7) u64 {
    var value: u64 = 0;
    var index: u7 = size;
    while (index > 0) {
        index -= 1;
        value = (value << 8) | header[@intCast(at + index)];
    }
    return value;
}

fn firstPage(segment: abi.fb_elf_segment) u128 {
    return segment.vaddr / page;
}

fn lastPage(segment: abi.fb_elf_segment) u128 {
    return (@as(u128, segment.vaddr) + segment.memsz - 1) / page;
}

fn model(raw: *const Header, length: u64) Model {
    model_copy = raw.*;
    if (length < header_bytes) @memset(model_copy[@intCast(length)..], 0);
    const header = &model_copy;

    if (length < 64 or length > abi.FB_ELF_MAX_BYTES) return .{ .reason = .length };
    if (!std.mem.eql(u8, header[0..4], "\x7fELF") or header[4] != 2 or header[5] != 1 or header[6] != 1) return .{ .reason = .ident };
    if (le(header, 16, 2) != 2 or le(header, 18, 2) != 243 or le(header, 20, 4) != 1 or le(header, 54, 2) != 56) return .{ .reason = .kind };
    const table: u128 = le(header, 32, 8);
    const entries: u128 = le(header, 56, 2);
    if (entries == 0 or entries > 16) return .{ .reason = .table };
    const end = table + entries * 56;
    if (end > header_bytes or end > length) return .{ .reason = .table };

    var result: Model = .{ .reason = .ok };
    var index: u128 = 0;
    while (index < entries) : (index += 1) {
        const at = table + index * 56;
        switch (le(header, at, 4)) {
            2, 3, 7 => return .{ .reason = .banned },
            1 => {},
            else => continue,
        }
        const perm: u64 = switch (le(header, at + 4, 4)) {
            4 => abi.FB_PERM_READ,
            6 => abi.FB_PERM_READ_WRITE,
            5 => abi.FB_PERM_READ_EXECUTE,
            else => return .{ .reason = .flags },
        };
        const segment: abi.fb_elf_segment = .{
            .vaddr = le(header, at + 16, 8),
            .memsz = le(header, at + 40, 8),
            .offset = le(header, at + 8, 8),
            .filesz = le(header, at + 32, 8),
            .perm = perm,
        };
        if (result.count == abi.FB_ELF_MAX_SEGMENTS) return .{ .reason = .too_many };
        if (segment.vaddr < image_base or segment.memsz == 0 or @as(u128, segment.vaddr) + segment.memsz > image_limit) return .{ .reason = .window };
        if (segment.filesz > segment.memsz) return .{ .reason = .sizes };
        if (@as(u128, segment.offset) + segment.filesz > length) return .{ .reason = .file };
        if (segment.vaddr % page != segment.offset % page) return .{ .reason = .alignment };
        for (result.segments[0..result.count]) |other| {
            // Dos intervalos de páginas se cortan si cada uno empieza antes
            // de que acabe el otro.
            if (firstPage(segment) <= lastPage(other) and firstPage(other) <= lastPage(segment)) return .{ .reason = .overlap };
        }
        result.segments[result.count] = segment;
        result.count += 1;
    }
    if (result.count == 0) return .{ .reason = .empty };
    result.start = le(header, 24, 8);
    if (result.start % 2 != 0) return .{ .reason = .entry };
    for (result.segments[0..result.count]) |segment| {
        if (segment.perm == abi.FB_PERM_READ_EXECUTE and result.start >= segment.vaddr and
            @as(u128, result.start) < @as(u128, segment.vaddr) + segment.memsz) return result;
    }
    return .{ .reason = .entry };
}

// ---------------------------------------------------------------------------

fn fail(what: []const u8, round: u64) noreturn {
    uart.print(what);
    uart.print(" (vuelta ");
    uart.printDecimal(round);
    uart.print(")\n");
    @panic("la comprobacion de ELF no hace lo que dice su especificacion");
}

fn same(a: abi.fb_elf_segment, b: abi.fb_elf_segment) bool {
    return a.vaddr == b.vaddr and a.memsz == b.memsz and a.offset == b.offset and a.filesz == b.filesz and a.perm == b.perm;
}

/// Compara lo que dice SPARK con el modelo.
fn agree(header: *const Header, length: u64, round: u64) Reason {
    const got = check(header, length);
    const wanted = model(header, length);
    if (got.status != abi.FB_ELF_OK and got.status != abi.FB_ELF_INVALID) fail("estado desconocido", round);
    if ((got.status == abi.FB_ELF_OK) != (wanted.reason == .ok)) {
        uart.print("modelo: ");
        uart.print(@tagName(wanted.reason));
        uart.print(", SPARK: ");
        uart.printDecimal(got.status);
        uart.print("\n");
        fail("SPARK y el modelo no deciden lo mismo", round);
    }
    if (wanted.reason == .ok) {
        if (got.count != wanted.count or got.start != wanted.start) fail("otros segmentos u otra entrada", round);
        for (got.segments[0..got.count], wanted.segments[0..wanted.count]) |a, b| {
            if (!same(a, b)) fail("un segmento distinto", round);
        }
    }
    return wanted.reason;
}

fn testRealElf() void {
    const elf = elfHello();
    @memset(&original, 0);
    @memcpy(original[0..@min(elf.len, header_bytes)], elf[0..@min(elf.len, header_bytes)]);
    const got = check(&original, elf.len);
    if (got.status != abi.FB_ELF_OK or got.count != 3) @panic("el ELF de pruebas no se acepta");
    const perms = [_]u64{ abi.FB_PERM_READ_EXECUTE, abi.FB_PERM_READ, abi.FB_PERM_READ_WRITE };
    for (got.segments[0..3], perms) |segment, perm| {
        if (segment.perm != perm or segment.vaddr % page != 0) @panic("el ELF de pruebas tiene otros segmentos");
    }
    if (got.start != got.segments[0].vaddr) @panic("el ELF de pruebas empieza en otro sitio");
    // .bss: más memoria que archivo.
    if (got.segments[2].memsz <= got.segments[2].filesz) @panic("el ELF de pruebas no tiene .bss");
    _ = agree(&original, elf.len, 0);
    testCutTable();
    passed("el ELF de pruebas (Rust, con .data y .bss) se acepta con sus tres segmentos: codigo RX, constantes R y datos RW");
}

/// Una tabla de cabeceras de programa que el final del archivo corta. Lo
/// que queda detrás del archivo es cero, una entrada PT_NULL que no carga
/// nada, así que el resto del archivo es válido y solo la regla de la tabla
/// lo rechaza. Las cabeceras al azar casi nunca llegan aquí: tendrían que
/// cortar la tabla y a la vez tener todos los bytes de los segmentos antes
/// del corte.
fn testCutTable() void {
    @memset(&working, 0);
    @memcpy(working[0..4], "\x7fELF");
    working[4] = 2;
    working[5] = 1;
    working[6] = 1;
    const fields = [_]struct { at: u64, size: u7, value: u64 }{
        .{ .at = 16, .size = 2, .value = 2 },          .{ .at = 18, .size = 2, .value = 243 },
        .{ .at = 20, .size = 4, .value = 1 },          .{ .at = 24, .size = 8, .value = image_base },
        .{ .at = 32, .size = 8, .value = 64 },         .{ .at = 54, .size = 2, .value = 56 },
        .{ .at = 56, .size = 2, .value = 2 },
        // Un único segmento de código, el principio del propio archivo.
        .{ .at = 64, .size = 4, .value = 1 },          .{ .at = 68, .size = 4, .value = 5 },
        .{ .at = 72, .size = 8, .value = 0 },          .{ .at = 80, .size = 8, .value = image_base },
        .{ .at = 96, .size = 8, .value = 120 },        .{ .at = 104, .size = 8, .value = 120 },
    };
    for (fields) |f| write(&working, .{ .at = f.at, .size = f.size }, f.value);
    // Entera, la tabla cabe (64 + 2 * 56 = 176 bytes) y se acepta.
    if (agree(&working, 176, 0) != .ok) @panic("la cabecera de la tabla cortada no es valida");
    // Cortada tras la primera entrada, se rechaza aunque lo que falta sea cero.
    if (agree(&working, 120, 0) != .table) @panic("la tabla cortada no se rechaza por la tabla");
    if (check(&working, 120).status == abi.FB_ELF_OK) @panic("SPARK acepta una tabla que se sale del archivo");
}

// Un generador de números al azar reproducible (xorshift64*).
var seed: u64 = 0x42e1_f00d_c0de_5eed;

fn random() u64 {
    seed ^= seed >> 12;
    seed ^= seed << 25;
    seed ^= seed >> 27;
    return seed *% 0x2545_f491_4f6c_dd1d;
}

fn below(limit: u64) u64 {
    return random() % limit;
}

const Field = struct { at: u64, size: u7 };

/// Campos que se pueden corromper: los de la cabecera y los de cada
/// cabecera de programa, y tres más que el ELF no tiene (y que solo
/// cuentan si se sube e_phnum).
fn field(index: u64) Field {
    const header_fields = [_]Field{
        .{ .at = 0, .size = 1 },  .{ .at = 4, .size = 1 },  .{ .at = 5, .size = 1 },  .{ .at = 6, .size = 1 },
        .{ .at = 16, .size = 2 }, .{ .at = 18, .size = 2 }, .{ .at = 20, .size = 4 }, .{ .at = 24, .size = 8 },
        .{ .at = 24, .size = 8 }, .{ .at = 32, .size = 8 }, .{ .at = 54, .size = 2 }, .{ .at = 56, .size = 2 },
    };
    if (index < header_fields.len) return header_fields[index];
    const entry_fields = [_]Field{
        .{ .at = 0, .size = 4 },  .{ .at = 4, .size = 4 },  .{ .at = 8, .size = 8 },
        .{ .at = 16, .size = 8 }, .{ .at = 32, .size = 8 }, .{ .at = 40, .size = 8 },
    };
    const rest = index - header_fields.len;
    return .{ .at = 64 + (rest / entry_fields.len) * 56 + entry_fields[rest % entry_fields.len].at, .size = entry_fields[rest % entry_fields.len].size };
}

const field_count: u64 = 12 + 6 * 6;

fn read(header: *const Header, f: Field) u64 {
    return le(header, f.at, f.size);
}

fn write(header: *Header, f: Field, value: u64) void {
    var index: u64 = 0;
    while (index < f.size) : (index += 1) header[@intCast(f.at + index)] = @truncate(value >> @intCast(8 * index));
}

fn mutate(header: *Header, length: u64) void {
    switch (below(12)) {
        // Más cabeceras de programa: copias de las tres del ELF, casi siempre
        // movidas a páginas libres de la ventana (si no, se pisan); con más de
        // FB_ELF_MAX_SEGMENTS cargables, sobran.
        0 => {
            const total = 4 + below(3);
            var index: u64 = 3;
            while (index < total) : (index += 1) {
                const from = 64 + below(3) * 56;
                @memcpy(header[@intCast(64 + index * 56)..][0..56], header[@intCast(from)..][0..56]);
                if (below(4) != 0) {
                    const vaddr: Field = .{ .at = 64 + index * 56 + 16, .size = 8 };
                    write(header, vaddr, read(header, vaddr) +% (index - 2) * 0x8000);
                }
            }
            write(header, .{ .at = 56, .size = 2 }, total);
            return;
        },
        // Ningún segmento cargable: todas a tipos que se ignoran.
        1 => {
            const ignored = [_]u64{ 0, 4, 6, 0x6474e551, 0x70000003 };
            var index: u64 = 0;
            while (index < 3) : (index += 1) write(header, .{ .at = 64 + index * 56, .size = 4 }, ignored[below(ignored.len)]);
            return;
        },
        else => {},
    }
    const f = field(below(field_count));
    const current = read(header, f);
    const specials = [_]u64{
        0,                  1,                  2,               3,           4,           5,           6,
        7,                  243,                56,              image_base,  image_limit, image_limit - 1,
        image_base + 0x1000, image_base + 0x3000, image_base + 0x5000, length, page, 65536, std.math.maxInt(u64),
        image_limit - image_base, 0x6474e551,
    };
    const value: u64 = switch (below(6)) {
        0 => random(),
        1 => current +% below(5) -% 2,
        2 => current +% (below(5) -% 2) *% page,
        3, 4 => specials[below(specials.len)],
        else => read(header, field(below(field_count))),
    };
    write(header, f, value);
}

fn testRandomHeaders() void {
    const elf = elfHello();
    // testRealElf dejó en `original` la cabecera del ELF.
    var counts = [_]u64{0} ** @typeInfo(Reason).@"enum".fields.len;
    const rounds: u64 = 20000;
    var round: u64 = 1;
    while (round <= rounds) : (round += 1) {
        working = original;
        var length: u64 = elf.len;
        if (below(8) == 0) {
            const lengths = [_]u64{ 0, 63, 64, elf.len - 1, elf.len + 1, abi.FB_ELF_MAX_BYTES, abi.FB_ELF_MAX_BYTES + 1, below(70000), 0x1000, 0x2000 };
            length = lengths[below(lengths.len)];
        }
        var mutations = 1 + below(3);
        while (mutations > 0) : (mutations -= 1) mutate(&working, length);
        counts[@intFromEnum(agree(&working, length, round))] += 1;
    }

    // Que la batería haya pasado de verdad por cada motivo.
    for (counts, 0..) |count, index| {
        if (count < 20) {
            uart.print("motivo ");
            uart.print(@tagName(@as(Reason, @enumFromInt(index))));
            uart.print(": ");
            uart.printDecimal(count);
            uart.print(" veces\n");
            @panic("las cabeceras al azar no ejercitaron todos los casos");
        }
    }
    uart.print("   aceptadas y motivos de rechazo:");
    for (counts, 0..) |count, index| {
        uart.print(" ");
        uart.print(@tagName(@as(Reason, @enumFromInt(index))));
        uart.print(" ");
        uart.printDecimal(count);
    }
    uart.print("\n");
    passed("20000 cabeceras ELF corrompidas al azar: SPARK y un modelo aparte aceptan y rechazan lo mismo, con los mismos segmentos, y cada motivo de rechazo aparece");
}

/// El byte i del archivo de la prueba del cargador.
fn pattern(index: u64) u8 {
    return @truncate((index *% 7 +% 3) ^ (index >> 8));
}

/// Hito 43: un segmento cargado desde una imagen sellada, en dos espacios.
/// Los dos ven los mismos bytes que con el cargador de siempre; las páginas
/// de código y de constantes son las mismas (las de la imagen) y ninguno
/// puede escribirlas; las de datos son propias de cada uno.
fn testSealedRound(image: *const @import("process.zig").ElfImage, round: u64) void {
    const region = @import("region.zig");
    const process = @import("process.zig");
    const selftest_user = @import("selftest_user.zig");
    const segment = image.segments[0];
    const sealed = process.sealForTest(image) orelse fail("no se pudo sellar el segmento", round);

    _ = selftest_user.poisonFreeFrames();
    const a = process.loadSealedForTest(sealed) orelse fail("no se pudo cargar desde la imagen", round);
    const b = process.loadSealedForTest(sealed) orelse fail("no se pudo cargar dos veces desde la imagen", round);
    checkLoaded(a, segment, round);
    checkLoaded(b, segment, round);

    var va = segment.vaddr / page * page;
    var index: u64 = 0;
    while (va < segment.vaddr + segment.memsz) : ({
        va += page;
        index += 1;
    }) {
        const in_a = abi.fb_uspace_translate(a, va, abi.FB_ACCESS_READ);
        const in_b = abi.fb_uspace_translate(b, va, abi.FB_ACCESS_READ);
        if (segment.perm == abi.FB_PERM_READ_WRITE) {
            if (in_a == in_b) fail("dos procesos comparten una pagina de datos", round);
            if (in_a == abi.fb_uspace_region_frame(sealed, index)) fail("una pagina de datos es la de la imagen", round);
        } else {
            if (in_a != in_b or in_a != abi.fb_uspace_region_frame(sealed, index)) fail("el codigo no es la pagina de la imagen", round);
        }
    }

    // La imagen nunca se mapea con escritura ni da su dirección para DMA,
    // aunque el espacio esté unido a ella. Para leer, sí.
    const free_va = image_limit;
    if (abi.fb_uspace_region_map(a, sealed, 0, free_va, abi.FB_PERM_READ_WRITE) != abi.FB_USPACE_INVALID) fail("una imagen se mapea con escritura", round);
    if (abi.fb_uspace_region_frame_for(a, sealed, 0) != 0) fail("una imagen da su direccion para DMA", round);
    if (abi.fb_uspace_region_map(a, sealed, 0, free_va, abi.FB_PERM_READ) != abi.FB_USPACE_OK) fail("una imagen no se mapea para leer", round);
    if (abi.fb_uspace_translate(a, free_va, abi.FB_ACCESS_WRITE) != 0) fail("una imagen mapeada para leer se puede escribir", round);

    process.destroyForTest(a);
    process.destroyForTest(b);
    if (!region.alive(sealed)) fail("la imagen murio mientras el kernel la retenia", round);
    region.release(sealed);
    if (region.alive(sealed)) fail("la imagen sigue viva sin nadie que la alcance", round);
}

/// Hito 43: solo una región sellada se mapea con ejecución, y la de datos
/// de un proceso no cambia la de otro.
fn testSealedRules() void {
    const region = @import("region.zig");
    const process = @import("process.zig");
    const elf = elfHello();
    const file_pages = (elf.len + page - 1) / page;
    const file = region.create(file_pages) orelse @panic("sin region para el ELF de pruebas");
    var index: u64 = 0;
    while (index < elf.len) : (index += 1) {
        const frame: [*]u8 = @ptrFromInt(abi.fb_uspace_region_frame(file, index / page));
        frame[index % page] = elf[index];
    }
    const got = check(&original, elf.len);
    var image: process.ElfImage = .{ .region = file, .segments = got.segments, .count = got.count, .start = got.start };
    const sealed = process.sealForTest(&image) orelse @panic("no se pudo sellar el ELF de pruebas");
    // La imagen no depende del archivo.
    region.release(file);
    if (region.alive(file)) @panic("el archivo sigue vivo");

    const a = process.loadSealedForTest(sealed) orelse @panic("no se pudo cargar el ELF sellado");
    const b = process.loadSealedForTest(sealed) orelse @panic("no se pudo cargar dos veces el ELF sellado");
    var data: abi.fb_elf_segment = undefined;
    for (got.segments[0..got.count]) |segment| {
        if (segment.perm == abi.FB_PERM_READ_WRITE) data = segment;
    }
    // Lo que uno escribe en sus datos, el otro no lo ve.
    const in_a: [*]u8 = @ptrFromInt(abi.fb_uspace_translate(a, data.vaddr / page * page, abi.FB_ACCESS_WRITE));
    const in_b: [*]const u8 = @ptrFromInt(abi.fb_uspace_translate(b, data.vaddr / page * page, abi.FB_ACCESS_READ));
    const offset = data.vaddr % page;
    const before = in_b[offset];
    in_a[offset] = ~before;
    if (in_b[offset] != before) @panic("los datos de un proceso cambian los de otro");

    // Sin sellar, sin ejecución, aunque el espacio esté unido a la región.
    const plain = region.create(1) orelse @panic("sin region sin sellar");
    if (abi.fb_uspace_region_attach(a, plain) != abi.FB_USPACE_OK) @panic("no se pudo unir a la region");
    if (abi.fb_uspace_region_map(a, plain, 0, image_limit, abi.FB_PERM_READ_EXECUTE) != abi.FB_USPACE_INVALID) @panic("una region sin sellar se mapea con ejecucion");
    if (abi.fb_uspace_region_map(a, sealed, 0, image_limit, abi.FB_PERM_READ_EXECUTE) != abi.FB_USPACE_OK) @panic("una imagen no se mapea con ejecucion");

    process.destroyForTest(a);
    process.destroyForTest(b);
    region.release(plain);
    region.release(sealed);
    if (region.alive(sealed) or region.alive(plain)) @panic("una region sigue viva sin nadie que la alcance");
    // Una región nueva con el número de la imagen no hereda nada de ella.
    var reused: [2]u64 = undefined;
    for (&reused) |*number| {
        number.* = region.create(1) orelse @panic("sin region para reutilizar");
    }
    for (reused) |number| {
        if (region.isSealed(number)) @panic("una region nueva hereda el sello de una imagen");
        region.release(number);
    }
    passed("imagenes selladas: el ELF de pruebas no depende del archivo, dos procesos comparten su codigo y no sus datos, y solo una imagen se mapea con ejecucion (nunca con escritura ni para DMA)");
}

/// El cargador: con segmentos que empiezan y acaban en cualquier punto de
/// sus páginas, y marcos llenos de basura de antes, cada byte de cada
/// página mapeada es el del archivo dentro de [vaddr, vaddr + filesz) y 0
/// fuera. Con los permisos de su segmento.
/// Cada byte de cada página del segmento es el del archivo o cero, con los
/// permisos del segmento, y ni una página más.
fn checkLoaded(space: u64, segment: abi.fb_elf_segment, round: u64) void {
    const process = @import("process.zig");
    var va = segment.vaddr / page * page;
    while (va < segment.vaddr + segment.memsz) : (va += page) {
        // Las páginas de datos sin bytes del archivo llegan al primer acceso
        // (Hito 44); las demás ya están.
        const has_file = segment.filesz != 0 and va < segment.vaddr + segment.filesz;
        const lazy = segment.perm == abi.FB_PERM_READ_WRITE and !has_file;
        if (lazy != (abi.fb_uspace_translate(space, va, abi.FB_ACCESS_READ) == 0)) fail("una pagina de datos sin bytes mapeada antes de tocarla, o una con bytes sin mapear", round);
        if (process.reservedForTest(space, va) != lazy) fail("una reserva que no es una pagina de datos sin bytes", round);
        if (lazy) process.touchForTest(space, va);
        const physical = abi.fb_uspace_translate(space, va, abi.FB_ACCESS_READ);
        if (physical == 0) fail("una pagina del segmento sin mapear", round);
        const writable = abi.fb_uspace_translate(space, va, abi.FB_ACCESS_WRITE) != 0;
        if (writable != (segment.perm == abi.FB_PERM_READ_WRITE)) fail("una pagina con otros permisos", round);
        const bytes: [*]const u8 = @ptrFromInt(physical);
        var byte: u64 = 0;
        while (byte < page) : (byte += 1) {
            const address = va + byte;
            const wanted: u8 = if (address >= segment.vaddr and address < segment.vaddr + segment.filesz)
                pattern(segment.offset + (address - segment.vaddr))
            else
                0;
            if (bytes[byte] != wanted) fail("un byte cargado que no es ni del archivo ni cero", round);
        }
    }
    if (abi.fb_uspace_translate(space, va, abi.FB_ACCESS_READ) != 0 or process.reservedForTest(space, va)) fail("una pagina de mas", round);
}

fn testLoaderBytes() void {
    const region = @import("region.zig");
    const process = @import("process.zig");
    const selftest_user = @import("selftest_user.zig");
    const file_pages: u64 = 4;
    const number = region.create(file_pages) orelse @panic("sin region para la prueba del cargador");
    var index: u64 = 0;
    while (index < file_pages * page) : (index += 1) {
        const frame: [*]u8 = @ptrFromInt(abi.fb_uspace_region_frame(number, index / page));
        frame[index % page] = pattern(index);
    }

    const perms = [_]u64{ abi.FB_PERM_READ, abi.FB_PERM_READ_WRITE, abi.FB_PERM_READ_EXECUTE };
    var round: u64 = 1;
    while (round <= 100) : (round += 1) {
        const within = below(page);
        const offset = below(3) * page + within;
        const filesz = below(file_pages * page - offset + 1);
        const memsz = @max(1, filesz + below(2 * page));
        const segment: abi.fb_elf_segment = .{
            .vaddr = image_base + (1 + below(8)) * page + within,
            .memsz = memsz,
            .offset = offset,
            .filesz = filesz,
            .perm = perms[below(perms.len)],
        };
        var image: process.ElfImage = .{ .region = number, .segments = undefined, .count = 1, .start = segment.vaddr };
        image.segments[0] = segment;

        _ = selftest_user.poisonFreeFrames();
        const space = process.loadElfForTest(&image) orelse @panic("el cargador no pudo cargar");
        checkLoaded(space, segment, round);
        process.destroyForTest(space);

        // Hito 43: el mismo segmento desde una imagen sellada, en dos espacios.
        testSealedRound(&image, round);
    }
    region.release(number);
    passed("el cargador, con 100 segmentos que empiezan y acaban en cualquier punto de su pagina sobre marcos con basura: cada byte es el del archivo o cero, con los permisos del segmento; y lo mismo desde una imagen sellada en dos espacios: el codigo es la pagina de la imagen, los datos propios");
}

pub fn run() void {
    testRealElf();
    testRandomHeaders();
    testLoaderBytes();
    testSealedRules();
}
