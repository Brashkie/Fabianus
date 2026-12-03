// SPDX-License-Identifier: GPL-3.0-or-later
//! Procesos de usuario: un espacio de direcciones propio y un hilo que lo ejecuta.
//!
//! Hito 41: un proceso puede crear otros (spawnChild), con una capability
//! Program. El hijo recibe copias de capabilities del padre, y en un
//! endpoint con Grant, una marca nueva (Cap_Core.Mint). El padre recibe una
//! capability Process que nombra un registro: con ella sabe cómo terminó el
//! hijo o lo mata. Un hijo muerto queda como zombi (su resultado, ya sin
//! memoria) mientras alguna capability Process lo nombre, como en Linux
//! hasta waitpid.
//!
//! Hito 42: el programa puede venir de un archivo. El padre lo deja en una
//! región y el kernel lo carga si SPARK (Elf_Check) lo acepta, con la
//! cabecera copiada antes de mirarla: cada segmento en su ventana, sin
//! pisarse y nunca escribible y ejecutable a la vez.
//!
//! Hito 43: un ELF comprobado puede guardarse en una imagen sellada, una
//! región que nadie puede escribir. Los procesos lanzados desde ella
//! comparten sus páginas de código y de constantes, y solo copian sus datos.
//!
//! Hito 44: páginas bajo demanda. La pila (16 páginas) y las páginas de
//! `.bss` sin bytes del archivo no se mapean al crear el proceso: se
//! reservan (Demand_Map, en SPARK) y cada una recibe un marco a cero en su
//! primer acceso, desde el programa (un fallo de página) o desde el kernel
//! (copyFromUser). Un proceso solo paga las páginas que usa.

const abi = @import("abi.zig").c;
const device = @import("device.zig");
const ipc = @import("ipc.zig");
const sleep = @import("sleep.zig");
const memory = @import("memory.zig");
const paging = @import("paging.zig");
const riscv = @import("riscv.zig");
const thread = @import("thread.zig");
const hart = @import("hart.zig");
const ipi = @import("ipi.zig");
const kernel_lock = @import("kernel_lock.zig");
const std = @import("std");

const page_size: u64 = abi.FB_PAGE_SIZE;
const user_base: u64 = abi.FB_USER_BASE;
const user_stack_top: u64 = abi.FB_USER_STACK_TOP;
const user_stack_pages: u64 = abi.FB_USER_STACK_PAGES;

/// Mismo orden que la tabla del final de arch/riscv64/user.S.
pub const Program = enum(usize) {
    hello,
    registers,
    spin,
    isolated,
    zerocheck,
    deputy,
    fault_csr,
    fault_sret,
    fault_load_kernel,
    fault_store_kernel,
    fault_jump_kernel,
    fault_store_text,
    fault_exec_stack,
    fault_stack_guard,
    fault_device,
    bench_syscall,
    bench_yield,
    no_caps,
    cap_rights,
    console_server,
    console_client,
    ping,
    pong,
    granter,
    grantee,
    ipc_sender,
    ipc_fifo_receiver,
    ipc_blocked,
    bench_ping,
    bench_pong,
    uart_driver,
    device_denied,
    device_rights,
    device_touch,
    device_holder,
    device_thief,
    device_exec,
    uart_client,
    uart_stopper,
    uart_reader,
    uart_loop_client,
    uart_loop_finish,
    device_irq_taker,
    uart_loop_on,
    bench_write,
    bench_driver_client,
    bench_loop_writer,
    bench_loop_reader,
    call_client,
    call_server,
    call_server_dies,
    call_expect_peer,
    send_expect_peer,
    call_checks,
    call_server_lost,
    call_long,
    call_server_pair,
    call_once,
    sched_set,
    sched_lower,
    defer_server,
    go_sender,
    reply_to_other,
    defer_then_die,
    defer_three,
    defer_then_serve,
    defer_wait,
    uart_call_reader,
    bench_call_read,
    bench_defer_reader,
    bench_defer_writer,
    latency_probe,
    call_forwarder,
    sleep_forever,
    signal_taker,
    bench_call,
    bench_serve,
    bench_xcall,
    bench_xserve,
    call_server_spin,
    shm_writer,
    shm_reader,
    shm_store,
    shm_map_status,
    shm_map_twice,
    shm_giver,
    shm_taker,
    bench_shm_produce,
    bench_shm_consume,
    bench_copy_produce,
    bench_copy_consume,
    bench_shm_map,
    disk_driver,
    disk_check,
    dma_status,
    bench_disk,
    fs_server,
    fs_check,
    fs_crash,
    exit_arg,
    spawn_check,
    exec_check,
    lazy_stack,
};

/// Capability que el kernel concede a un proceso al crearlo, con su marca
/// (0 sin marca).
pub const Grant = struct { slot: u64, kind: u64, object: u64, rights: u64, badge: u64 = 0 };

/// Consola en el hueco 0: la mínima autoridad para imprimir.
pub const console_grant = [_]Grant{.{
    .slot = 0,
    .kind = abi.FB_CAP_CONSOLE,
    .object = 0,
    .rights = abi.FB_RIGHT_SEND,
}};

extern const fb_user_program_table: [@typeInfo(Program).@"enum".fields.len][2]u64;

pub const Kind = enum { running, exited, faulted, killed };

pub const Result = struct {
    kind: Kind = .running,
    /// Código de salida, o scause si el proceso falló.
    value: u64 = 0,
    /// stval si el proceso falló.
    address: u64 = 0,
};

var spaces = [_]u64{0} ** thread.max_threads;
var results = [_]Result{.{}} ** thread.max_threads;
var kill_flags = [_]bool{false} ** thread.max_threads;

pub fn init() void {
    const kernel_root: [*]const u64 = @ptrCast(@alignCast(&abi.fb_page_pool));
    const status = abi.fb_uspace_init(
        @intFromPtr(&abi.fb_user_pool),
        memory.base,
        memory.frame_count,
        kernel_root,
    );
    if (status != abi.FB_USPACE_OK) @panic("no se pudieron iniciar los espacios de usuario");
}

/// Reserva y mapea una página ya borrada: nada de su dueño anterior llega aquí.
fn mapZeroed(space: u64, va: u64, perm: u64) ?[*]u8 {
    const physical = abi.fb_uspace_map(space, va, perm);
    if (physical < page_size) return null;
    const page: [*]u8 = @ptrFromInt(physical);
    @memset(page[0..page_size], 0);
    return page;
}

fn loadImage(space: u64, image: []const u8) bool {
    var offset: usize = 0;
    while (offset < image.len) : (offset += page_size) {
        const page = mapZeroed(space, user_base + offset, abi.FB_PERM_READ_EXECUTE) orelse return false;
        const length = @min(image.len - offset, page_size);
        @memcpy(page[0..length], image[offset..][0..length]);
    }
    return reserveStack(space);
}

/// Un programa ELF ya comprobado (Elf_Check): sus segmentos, la entrada y
/// la región de donde salen sus bytes.
pub const ElfImage = struct {
    region: u64,
    segments: [abi.FB_ELF_MAX_SEGMENTS]abi.fb_elf_segment,
    count: u64,
    start: u64,
};

/// Escribe la página `va` de un segmento en `frame`: los bytes del archivo
/// que le tocan (de la región `region`) y el resto a cero. Elf_Check
/// demuestra que los segmentos no comparten páginas, caen en la ventana de
/// la imagen y sus bytes están en el archivo, y que vaddr y offset empiezan
/// en el mismo punto de su página: los bytes de una página de memoria salen
/// de una sola página de la región.
///
/// Cada byte de la página se escribe una sola vez: los del archivo se
/// copian y solo el resto se pone a cero. Entre los dos cubren la página
/// entera, así que nada de su dueño anterior queda en ella.
inline fn fillPage(frame: [*]u8, va: u64, segment: abi.fb_elf_segment, region: u64) void {
    // Los bytes del archivo en esta página: [low, high).
    const low = @max(va, segment.vaddr);
    const high = @max(low, @min(va + page_size, segment.vaddr + segment.filesz));
    @memset(frame[0 .. low - va], 0);
    @memset(frame[high - va .. page_size], 0);
    if (low == high) return;
    const offset = segment.offset + (low - segment.vaddr);
    const source = abi.fb_uspace_region_frame(region, offset / page_size);
    if (source == 0) @panic("un segmento ELF fuera de su region");
    const bytes: [*]const u8 = @ptrFromInt(source);
    @memcpy(frame[low - va .. high - va], bytes[offset % page_size ..][0 .. high - low]);
}

/// Carga cada página de cada segmento en páginas propias del espacio,
/// salvo las de datos sin bytes del archivo, que se reservan.
fn loadElf(space: u64, image: *const ElfImage) bool {
    for (image.segments[0..image.count]) |segment| {
        var page = segment.vaddr / page_size;
        const end = page + storedPages(segment);
        if (!reserve(space, end * page_size, (page + pagesIn(segment)) * page_size)) return false;
        while (page < end) : (page += 1) {
            const physical = abi.fb_uspace_map(space, page * page_size, segment.perm);
            if (physical < page_size) return false;
            fillPage(@ptrFromInt(physical), page * page_size, segment, image.region);
        }
    }
    return reserveStack(space);
}

// ---------------------------------------------------------------------------
// Imágenes selladas (Hito 43).

/// Un programa ya comprobado y cargado en una región sellada. Las páginas
/// de cada segmento van seguidas en la región, desde `first`: todas, si el
/// segmento no es escribible; si lo es, solo las que tienen bytes del
/// archivo (`stored`), porque las demás empiezan a cero.
const SealedImage = struct {
    segments: [abi.FB_ELF_MAX_SEGMENTS]abi.fb_elf_segment = undefined,
    first: [abi.FB_ELF_MAX_SEGMENTS]u64 = undefined,
    stored: [abi.FB_ELF_MAX_SEGMENTS]u64 = undefined,
    count: u64 = 0,
    start: u64 = 0,
};

/// La imagen de cada región sellada (válida si region.isSealed).
var images = [_]SealedImage{.{}} ** (abi.FB_USPACE_MAX_REGIONS + 1);

fn pagesIn(segment: abi.fb_elf_segment) u64 {
    return (segment.vaddr + segment.memsz - 1) / page_size - segment.vaddr / page_size + 1;
}

/// Páginas de un segmento que guarda la imagen.
fn storedPages(segment: abi.fb_elf_segment) u64 {
    if (segment.perm != abi.FB_PERM_READ_WRITE) return pagesIn(segment);
    if (segment.filesz == 0) return 0;
    return (segment.vaddr + segment.filesz - 1) / page_size - segment.vaddr / page_size + 1;
}

/// FB_SYS_IMAGE_CREATE: comprueba el ELF, lo carga en una región sellada y
/// da al llamador una capability de ella en `slot`. Con el cerrojo global.
pub fn createImage(parent: u64, loader: u64, region_cap: u64, length: u64, slot: u64) u64 {
    if (slot >= abi.FB_CAP_SLOTS or abi.fb_cap_held(parent, slot) != 0) return abi.FB_ERR_INVALID;
    switch (resolve(parent, .{ .elf = .{ .loader = loader, .region = region_cap, .length = length } })) {
        .image => {},
        .failed => |status| return status,
    }
    const region = switch (sealLocked(&elf_image)) {
        .region => |region| region,
        .failed => |status| return status,
    };
    const rights = abi.FB_RIGHT_RECV | abi.FB_RIGHT_GRANT;
    if (abi.fb_cap_grant(parent, slot, abi.FB_CAP_REGION, @import("region.zig").object(region), rights) != abi.FB_CAP_OK) {
        @panic("no se pudo dar la capability de la imagen");
    }
    @import("region.zig").releaseLocked(region);
    return 0;
}

/// Carga un ELF ya comprobado en una región sellada nueva, que el kernel
/// retiene. Con el cerrojo global.
fn sealLocked(source: *const ElfImage) union(enum) { region: u64, failed: u64 } {
    var image: SealedImage = .{ .count = source.count, .start = source.start };
    var total: u64 = 0;
    for (source.segments[0..source.count], 0..) |segment, index| {
        image.segments[index] = segment;
        image.first[index] = total;
        image.stored[index] = storedPages(segment);
        total += image.stored[index];
    }
    if (total == 0 or total > abi.FB_IMAGE_MAX_PAGES) return .{ .failed = abi.FB_ERR_INVALID };

    // Quizá queda alguna región que ya nadie alcanza (borrar una capability
    // no las libera: crear una imagen es raro, y aquí se mira).
    @import("region.zig").reclaimLocked();
    const region = @import("region.zig").createSealedLocked(total) orelse return .{ .failed = abi.FB_ERR_BUSY };
    for (image.segments[0..image.count], 0..) |segment, index| {
        var page: u64 = 0;
        while (page < image.stored[index]) : (page += 1) {
            const physical = abi.fb_uspace_region_frame(region, image.first[index] + page);
            if (physical == 0) @panic("una imagen sin su pagina");
            fillPage(@ptrFromInt(physical), (segment.vaddr / page_size + page) * page_size, segment, source.region);
        }
    }
    images[region] = image;
    return .{ .region = region };
}

/// Para las pruebas: la región sellada de un ELF ya comprobado (retenida
/// por el kernel hasta region.release), o null.
pub fn sealForTest(source: *const ElfImage) ?u64 {
    const saved = riscv.disableInterruptsSaving();
    defer riscv.restoreInterrupts(saved);
    kernel_lock.enter();
    defer kernel_lock.leave();
    return switch (sealLocked(source)) {
        .region => |region| region,
        .failed => null,
    };
}

/// Para las pruebas: un espacio cargado desde una imagen, sin hilo.
pub fn loadSealedForTest(region: u64) ?u64 {
    const saved = riscv.disableInterruptsSaving();
    defer riscv.restoreInterrupts(saved);
    kernel_lock.enter();
    defer kernel_lock.leave();
    const space = abi.fb_uspace_create();
    if (space == 0) return null;
    if (!loadSealed(space, region)) {
        destroySpace(space);
        return null;
    }
    return space;
}

/// Mapea en el espacio las páginas de la imagen: las de código y
/// constantes, las de la región (compartidas); las de datos con bytes del
/// archivo, propias y copiadas de ella. Las demás se reservan.
fn loadSealed(space: u64, region: u64) bool {
    const image = &images[region];
    if (abi.fb_uspace_region_attach(space, region) != abi.FB_USPACE_OK) return false;
    for (image.segments[0..image.count], 0..) |segment, index| {
        const base = segment.vaddr / page_size;
        if (!reserve(space, (base + image.stored[index]) * page_size, (base + pagesIn(segment)) * page_size)) return false;
        var page: u64 = 0;
        while (page < image.stored[index]) : (page += 1) {
            const va = (base + page) * page_size;
            if (segment.perm != abi.FB_PERM_READ_WRITE) {
                if (abi.fb_uspace_region_map(space, region, image.first[index] + page, va, segment.perm) != abi.FB_USPACE_OK) return false;
                continue;
            }
            const physical = abi.fb_uspace_map(space, va, abi.FB_PERM_READ_WRITE);
            if (physical < page_size) return false;
            const frame: [*]u8 = @ptrFromInt(physical);
            const source: [*]const u8 = @ptrFromInt(abi.fb_uspace_region_frame(region, image.first[index] + page));
            @memcpy(frame[0..page_size], source[0..page_size]);
        }
    }
    return reserveStack(space);
}

/// Para las pruebas: un espacio con el ELF ya comprobado cargado, sin hilo.
pub fn loadElfForTest(image: *const ElfImage) ?u64 {
    const saved = riscv.disableInterruptsSaving();
    defer riscv.restoreInterrupts(saved);
    kernel_lock.enter();
    defer kernel_lock.leave();
    const space = abi.fb_uspace_create();
    if (space == 0) return null;
    if (!loadElf(space, image)) {
        destroySpace(space);
        return null;
    }
    return space;
}

pub fn destroyForTest(space: u64) void {
    const saved = riscv.disableInterruptsSaving();
    defer riscv.restoreInterrupts(saved);
    kernel_lock.enter();
    defer kernel_lock.leave();
    destroySpace(space);
}

/// Páginas a cero que un espacio recibe en su primer acceso (Hito 44): la
/// pila y las páginas de `.bss` sin bytes del archivo. Las reservas las
/// guarda y las mira SPARK (Demand_Map).
fn reserve(space: u64, low: u64, high: u64) bool {
    if (low == high) return true;
    return abi.fb_demand_add(space, low, high) == abi.FB_DEMAND_OK;
}

fn reserveStack(space: u64) bool {
    return reserve(space, user_stack_top - user_stack_pages * page_size, user_stack_top);
}

/// Un fallo de lectura o escritura en una página reservada y aún sin mapear:
/// se le da un marco a cero, solo de lectura y escritura, y el programa
/// repite la instrucción. Con el cerrojo global. Falso si la dirección no
/// es de una reserva o no hay marco: entonces el proceso muere por el fallo.
pub fn demandPage(space: u64, va: u64) bool {
    if (abi.fb_demand_find(space, va) != 1) return false;
    return mapZeroed(space, va & ~(page_size - 1), abi.FB_PERM_READ_WRITE) != null;
}

/// Para las pruebas: si `va` está en una reserva del espacio.
pub fn reservedForTest(space: u64, va: u64) bool {
    return abi.fb_demand_find(space, va) == 1;
}

/// Para las pruebas: la página reservada de `va` existe al volver, la haya
/// tocado ya el proceso o no.
pub fn touchForTest(space: u64, va: u64) void {
    const saved = riscv.disableInterruptsSaving();
    defer riscv.restoreInterrupts(saved);
    kernel_lock.enter();
    defer kernel_lock.leave();
    if (abi.fb_uspace_translate(space, va, abi.FB_ACCESS_READ) == 0 and !demandPage(space, va)) {
        @panic("una pagina reservada no se pudo mapear");
    }
}

/// Vacía un hueco (Cap_Core.Delete_Noting). Si con él murió la última
/// capability con una marca hacia un endpoint, avisa a su servidor: ese
/// cliente no volverá (Hito 40). Devuelve un FB_CAP_*.
pub fn deleteCap(space: u64, slot: u64) u64 {
    var status: u64 = abi.FB_CAP_INVALID;
    var gone: u64 = abi.FB_CAP_NO_OBJECT;
    abi.fb_cap_delete_noting(space, slot, &status, &gone);
    if (gone != abi.FB_CAP_NO_OBJECT) ipc.notifyGone(gone);
    // Quizá era la última capability de un zombi (Hito 41).
    if (status == abi.FB_CAP_OK) releaseZombies();
    return status;
}

/// Vacía la tabla de un proceso hueco a hueco, avisando como deleteCap: no
/// hay otra forma de quitar capabilities.
fn clearCaps(space: u64) void {
    var slot: u64 = 0;
    while (slot < abi.FB_CAP_SLOTS) : (slot += 1) {
        const status = deleteCap(space, slot);
        if (status != abi.FB_CAP_OK and status != abi.FB_CAP_DENIED) @panic("no se pudieron borrar las capabilities");
    }
}

fn destroySpace(space: u64) void {
    device.release(space);
    clearCaps(space);
    if (abi.fb_uspace_destroy(space) != abi.FB_USPACE_OK) @panic("no se pudo destruir el espacio");
    // Un número de espacio libre no tiene reservas: el siguiente empieza sin ellas.
    abi.fb_demand_clear(space);
    // Quizá era el último que alcanzaba alguna región compartida.
    @import("region.zig").reclaim();
}

/// Cómo arranca el proceso de cada espacio: su argumento y dónde empieza
/// (user_base, o la entrada de su ELF). Se escribe antes de crear el hilo,
/// que solo recibe el número del espacio: puede empezar en otro hart antes
/// de que spawnOn vuelva.
const Launch = struct { argument: u64 = 0, start: u64 = user_base };
var launches = [_]Launch{.{}} ** (abi.FB_USPACE_MAX + 1);

fn userMain(space: u64) callconv(.c) void {
    const launch = launches[space];
    // El kernel acaba de escribir el código del programa: este hart no debe
    // ejecutar lo que tuviera en su caché de instrucciones.
    asm volatile ("fence.i" ::: "memory");
    abi.fb_enter_user(launch.start, user_stack_top, launch.argument);
}

/// Crea un proceso listo. Devuelve el hilo, o null si falta algún recurso.
pub fn spawn(program: Program, argument: u64) ?u64 {
    return spawnWith(program, argument, &.{});
}

/// Como `spawn`, concediendo además las capabilities indicadas.
pub fn spawnWith(program: Program, argument: u64, grants: []const Grant) ?u64 {
    return spawnWithOn(@import("hart.zig").id(), program, argument, grants);
}

/// Como `spawnWith`, en el hart `target`.
pub fn spawnWithOn(target: u64, program: Program, argument: u64, grants: []const Grant) ?u64 {
    const saved = riscv.disableInterruptsSaving();
    defer riscv.restoreInterrupts(saved);

    const space = createSpace(program) orelse return null;
    for (grants) |grant| {
        if (abi.fb_cap_grant_badged(space, grant.slot, grant.kind, grant.object, grant.rights, grant.badge) != abi.FB_CAP_OK) {
            @panic("concesion de capability invalida");
        }
    }
    return startIn(target, space, argument, user_base);
}

/// Un espacio nuevo con la imagen del programa, aún sin capabilities.
fn createSpace(program: Program) ?u64 {
    const space = abi.fb_uspace_create();
    if (space == 0) return null;

    const bounds = fb_user_program_table[@intFromEnum(program)];
    const image: [*]const u8 = @ptrFromInt(bounds[0]);
    if (!loadImage(space, image[0 .. bounds[1] - bounds[0]])) {
        destroySpace(space);
        return null;
    }
    return space;
}

/// El hilo que ejecuta el espacio. Si no hay hilo, el espacio se destruye.
fn startIn(target: u64, space: u64, argument: u64, start: u64) ?u64 {
    const satp = paging.satpFor(abi.fb_uspace_root(space));
    launches[space] = .{ .argument = argument, .start = start };
    const id = thread.spawnOn(target, userMain, space, .off, satp) orelse {
        destroySpace(space);
        return null;
    };

    spaces[id] = space;
    results[id] = .{};
    kill_flags[id] = false;
    record_of[id] = no_record;
    return id;
}

/// Espacio del proceso actual; solo tiene sentido al atender una llamada suya.
pub fn currentSpace() u64 {
    return spaces[thread.currentId()];
}

pub fn spaceOf(id: u64) u64 {
    return spaces[id];
}

pub fn resultOf(id: u64) Result {
    return results[id];
}

/// El proceso morirá en la próxima interrupción que lo encuentre en modo usuario,
/// o en cuanto despierte si estaba esperando en un endpoint.
pub fn requestKill(id: u64) void {
    const saved = riscv.disableInterruptsSaving();
    defer riscv.restoreInterrupts(saved);
    // Con el global, como las llamadas al sistema: el proceso, o ya espera y
    // aquí se cancela su espera, o aún no ha entrado y verá la orden al entrar.
    kernel_lock.enter();
    defer kernel_lock.leave();
    @atomicStore(bool, &kill_flags[id], true, .seq_cst);
    @atomicStore(u64, @import("trap.zig").killWord(thread.trapStack(id).top), 1, .monotonic);
    const server = abi.fb_ipc_waits_for(id);
    if (abi.fb_ipc_cancel(id) == abi.FB_IPC_OK) {
        thread.unblock(id);
        // Al despertar recupera su contexto de toda la cadena que lo usaba:
        // los de más abajo pueden quedar con menos urgencia que sus clientes.
        ipc.refreshChain(server);
    }
    _ = sleep.cancel(id);
    // Si corre en otro hart, que se entere ya y no en su próximo tick.
    const home = thread.homeOf(id);
    if (home != hart.id()) ipi.send(home);
}

/// Si se ha pedido matar al proceso del hilo. Para diagnósticos.
pub fn killFlag(id: u64) bool {
    return kill_flags[id];
}

pub fn killRequested() bool {
    return @atomicLoad(bool, &kill_flags[thread.currentId()], .seq_cst);
}

/// Lo mismo al entrar una llamada al sistema, con el cerrojo global tomado:
/// requestKill escribe con él, así que basta una lectura sin barreras, y la
/// palabra está justo encima del marco del trap (trap.killWord).
pub inline fn killRequestedAt(frame: *const abi.fb_trap_frame) bool {
    return @atomicLoad(u64, @import("trap.zig").killWordOfFrame(frame), .monotonic) != 0;
}

/// Termina el proceso actual desde su trap. Sus tablas siguen activas hasta aquí,
/// así que primero hay que salir de ellas y solo entonces destruirlas.
pub fn terminateCurrent(result: Result) noreturn {
    const id = thread.currentId();
    if (spaces[id] == 0) @panic("un hilo del kernel no es un proceso");

    results[id] = result;
    thread.useKernelSpace();
    ipc.onDeath(id, spaces[id]);
    destroySpace(spaces[id]);
    spaces[id] = 0;
    // Ya sin capabilities: un zombi no nombra a nadie.
    finishRecord(id, result);
    abi.fb_thread_exit();
    @panic("un proceso terminado volvio a ejecutarse");
}

// ---------------------------------------------------------------------------
// Procesos que crean procesos (Hito 41).

/// Lo que deja lanzar una capability Program: su objeto indexa esta tabla,
/// que fija el kernel.
var launchable = [_]?Program{null} ** abi.FB_PROGRAMS;

pub fn setLaunchable(object: u64, program: ?Program) void {
    launchable[object] = program;
}

const RecordState = enum { free, alive, zombie };

/// Un proceso creado por otro: el objeto de sus capabilities Process.
const Record = struct {
    state: RecordState = .free,
    thread: u64 = 0,
    /// Endpoint al que avisar cuando muera, o no_endpoint.
    notify: u64 = no_endpoint,
    result: Result = .{},
};

const no_endpoint: u64 = abi.FB_CAP_NO_OBJECT;
const no_record: u64 = std.math.maxInt(u64);

var records = [_]Record{.{}} ** abi.FB_PROC_RECORDS;
/// El registro de cada hilo, o no_record si lo creó el kernel.
var record_of = [_]u64{no_record} ** thread.max_threads;

/// Una capability que recibe el hijo (ver FB_SYS_SPAWN).
pub const SpawnEntry = extern struct { from: u64, to: u64, rights: u64, flags: u64 };

/// El endpoint del hueco tiene Grant y los derechos pedidos: se puede dar
/// con una marca nueva.
fn canMint(parent: u64, entry: SpawnEntry) bool {
    if (abi.fb_cap_check(parent, entry.from, abi.FB_CAP_ENDPOINT, abi.FB_RIGHT_GRANT) == abi.FB_CAP_NO_OBJECT) return false;
    for ([_]u64{ abi.FB_RIGHT_SEND, abi.FB_RIGHT_RECV, abi.FB_RIGHT_GRANT }) |right| {
        if (entry.rights & right != 0 and
            abi.fb_cap_check(parent, entry.from, abi.FB_CAP_ENDPOINT, right) == abi.FB_CAP_NO_OBJECT) return false;
    }
    return true;
}

fn freeRecord() ?u64 {
    for (records, 0..) |record, index| {
        if (record.state == .free) return index;
    }
    return null;
}

/// FB_SYS_SPAWN, con la petición ya copiada. O todo o nada: antes de crear
/// nada se comprueba todo lo que puede fallar, salvo la falta de memoria o
/// de hilos, y entonces se deshace.
/// De dónde sale el programa del hijo.
pub const Source = union(enum) {
    /// FB_SYS_SPAWN: el hueco de una capability Program.
    program: u64,
    /// FB_SYS_SPAWN_ELF: el cargador, la región con el archivo y su longitud.
    elf: struct { loader: u64, region: u64, length: u64 },
    /// FB_SYS_SPAWN_IMAGE: el hueco de una imagen sellada (Hito 43).
    image: u64,
};

/// Un programa de la tabla, o el ELF que acaba de aceptar resolve (en
/// elf_image: no viaja por valor).
const Image = union(enum) {
    program: Program,
    elf,
    /// La región sellada de la imagen.
    sealed: u64,
};

/// La primera página del ELF, copiada antes de comprobarla: nadie puede
/// cambiarla mientras tanto. Solo se usa con el cerrojo global. Alineada como
/// las páginas de la región, para que la copia vaya por palabras y no byte a
/// byte (4 KiB: unas 3400 instrucciones menos por lanzamiento).
var elf_header: [abi.FB_ELF_HEADER_BYTES]u8 align(8) = undefined;
/// El último ELF comprobado, con el cerrojo global: el de la llamada en curso.
var elf_image: ElfImage = undefined;

/// Resuelve el programa del hijo, o devuelve el error de FB_SYS_SPAWN*.
fn resolve(parent: u64, source: Source) union(enum) { image: Image, failed: u64 } {
    switch (source) {
        .program => |cap| {
            const object = abi.fb_cap_check(parent, cap, abi.FB_CAP_PROGRAM, abi.FB_RIGHT_SEND);
            if (object == abi.FB_CAP_NO_OBJECT) return .{ .failed = abi.FB_ERR_CAP };
            if (object >= abi.FB_PROGRAMS) return .{ .failed = abi.FB_ERR_INVALID };
            const program = launchable[object] orelse return .{ .failed = abi.FB_ERR_INVALID };
            return .{ .image = .{ .program = program } };
        },
        .elf => |elf| {
            const loader = abi.fb_cap_check(parent, elf.loader, abi.FB_CAP_PROGRAM, abi.FB_RIGHT_SEND);
            if (loader != abi.FB_PROGRAM_ELF) return .{ .failed = abi.FB_ERR_CAP };
            const object = abi.fb_cap_check(parent, elf.region, abi.FB_CAP_REGION, abi.FB_RIGHT_RECV);
            if (object == abi.FB_CAP_NO_OBJECT) return .{ .failed = abi.FB_ERR_CAP };
            const region = object + 1;
            if (elf.length > @import("region.zig").pagesOf(region) * page_size) return .{ .failed = abi.FB_ERR_INVALID };

            // Lo que pase de la longitud, a cero: Elf_Check no debe ver bytes
            // que no son del archivo.
            const first = @min(elf.length, elf_header.len);
            if (first != 0) {
                const bytes: [*]const u8 = @ptrFromInt(abi.fb_uspace_region_frame(region, 0));
                @memcpy(elf_header[0..first], bytes[0..first]);
            }
            @memset(elf_header[first..], 0);
            var status: u64 = abi.FB_ELF_INVALID;
            elf_image.region = region;
            abi.fb_elf_check(&elf_header, elf.length, &elf_image.segments, &elf_image.count, &elf_image.start, &status);
            if (status != abi.FB_ELF_OK) return .{ .failed = abi.FB_ERR_INVALID };
            return .{ .image = .elf };
        },
        .image => |cap| {
            const object = abi.fb_cap_check(parent, cap, abi.FB_CAP_REGION, abi.FB_RIGHT_RECV);
            if (object == abi.FB_CAP_NO_OBJECT) return .{ .failed = abi.FB_ERR_CAP };
            const region = object + 1;
            if (!@import("region.zig").isSealed(region)) return .{ .failed = abi.FB_ERR_INVALID };
            return .{ .image = .{ .sealed = region } };
        },
    }
}

/// Un espacio nuevo con la imagen del programa o del ELF, aún sin capabilities.
fn createSpaceFor(image: *const Image) ?u64 {
    switch (image.*) {
        .program => |program| return createSpace(program),
        .elf => {
            const space = abi.fb_uspace_create();
            if (space == 0) return null;
            if (!loadElf(space, &elf_image)) {
                destroySpace(space);
                return null;
            }
            return space;
        },
        .sealed => |region| {
            const space = abi.fb_uspace_create();
            if (space == 0) return null;
            if (!loadSealed(space, region)) {
                destroySpace(space);
                return null;
            }
            return space;
        },
    }
}

pub fn spawnChild(
    parent: u64,
    source: Source,
    proc_slot: u64,
    notify_slot: u64,
    entries: []const SpawnEntry,
    argument: u64,
) u64 {
    const image = switch (resolve(parent, source)) {
        .image => |image| image,
        .failed => |status| return status,
    };
    if (proc_slot >= abi.FB_CAP_SLOTS or abi.fb_cap_held(parent, proc_slot) != 0) return abi.FB_ERR_INVALID;

    var notify = no_endpoint;
    if (notify_slot != abi.FB_CAP_SLOT_NONE) {
        notify = abi.fb_cap_check(parent, notify_slot, abi.FB_CAP_ENDPOINT, abi.FB_RIGHT_RECV);
        if (notify == abi.FB_CAP_NO_OBJECT) return abi.FB_ERR_CAP;
    }

    var used: u64 = 0;
    for (entries) |entry| {
        if (entry.to >= abi.FB_CAP_SLOTS or entry.rights > 7 or entry.flags > abi.FB_SPAWN_MINT) return abi.FB_ERR_INVALID;
        const bit = @as(u64, 1) << @intCast(entry.to);
        if (used & bit != 0) return abi.FB_ERR_INVALID;
        used |= bit;
        if (entry.flags == abi.FB_SPAWN_MINT and !canMint(parent, entry)) return abi.FB_ERR_CAP;
    }

    const record = freeRecord() orelse return abi.FB_ERR_BUSY;
    const space = createSpaceFor(&image) orelse return abi.FB_ERR_BUSY;

    // Primero las copias: deshacerlas no avisa a nadie, porque el padre
    // conserva cada marca.
    for (entries) |entry| {
        if (entry.flags != 0) continue;
        if (abi.fb_cap_give(parent, entry.from, space, entry.to, entry.rights) != abi.FB_CAP_OK) {
            destroySpace(space);
            return abi.FB_ERR_CAP;
        }
    }
    // Después las marcas nuevas, ya comprobadas: solo puede faltar contador.
    for (entries) |entry| {
        if (entry.flags == 0) continue;
        var status: u64 = abi.FB_CAP_INVALID;
        var badge: u64 = 0;
        abi.fb_cap_mint(parent, entry.from, space, entry.to, entry.rights, &status, &badge);
        if (status != abi.FB_CAP_OK) {
            destroySpace(space);
            return if (status == abi.FB_CAP_EXHAUSTED) abi.FB_ERR_BUSY else abi.FB_ERR_CAP;
        }
    }

    const rights = abi.FB_RIGHT_SEND | abi.FB_RIGHT_RECV | abi.FB_RIGHT_GRANT;
    if (abi.fb_cap_grant(parent, proc_slot, abi.FB_CAP_PROCESS, record, rights) != abi.FB_CAP_OK) {
        @panic("no se pudo dar la capability del hijo");
    }
    // En el hart del padre. Si no hay hilo, el espacio ya se destruyó (y
    // sus marcas nuevas murieron sin haberse usado).
    const start = switch (image) {
        .program => user_base,
        .elf => elf_image.start,
        .sealed => |region| images[region].start,
    };
    const id = startIn(thread.homeOf(thread.currentId()), space, argument, start) orelse {
        _ = deleteCap(parent, proc_slot);
        return abi.FB_ERR_BUSY;
    };
    records[record] = .{ .state = .alive, .thread = id, .notify = notify };
    record_of[id] = record;
    return 0;
}

/// El proceso del hilo murió: si lo creó otro, queda como zombi mientras
/// alguna capability Process lo nombre, y avisa a quien lo pidió.
fn finishRecord(id: u64, result: Result) void {
    kernel_lock.enter();
    defer kernel_lock.leave();
    const record = record_of[id];
    if (record == no_record) return;
    record_of[id] = no_record;
    if (abi.fb_cap_refers(abi.FB_CAP_PROCESS, record) == 0) {
        records[record] = .{};
        return;
    }
    records[record].state = .zombie;
    records[record].result = result;
    if (records[record].notify != no_endpoint) ipc.notifyChild(records[record].notify);
}

/// Un zombi que ya nadie nombra deja libre su registro.
fn releaseZombies() void {
    for (&records, 0..) |*record, index| {
        if (record.state == .zombie and abi.fb_cap_refers(abi.FB_CAP_PROCESS, index) == 0) record.* = .{};
    }
}

/// FB_SYS_PROC_STATUS.
pub fn childStatus(frame: *abi.fb_trap_frame) u64 {
    const record = abi.fb_cap_check(currentSpace(), frame.regs[10], abi.FB_CAP_PROCESS, abi.FB_RIGHT_RECV);
    if (record == abi.FB_CAP_NO_OBJECT) return abi.FB_ERR_CAP;
    const entry = records[record];
    switch (entry.state) {
        .alive => return abi.FB_ERR_BUSY,
        .free => @panic("una capability Process nombra un registro libre"),
        .zombie => {},
    }
    frame.regs[11] = switch (entry.result.kind) {
        .exited => abi.FB_PROC_EXITED,
        .faulted => abi.FB_PROC_FAULTED,
        .killed => abi.FB_PROC_KILLED,
        .running => @panic("un zombi sin resultado"),
    };
    frame.regs[12] = entry.result.value;
    frame.regs[13] = entry.result.address;
    return 0;
}

/// FB_SYS_PROC_KILL.
pub fn killChild(cap: u64) u64 {
    const record = abi.fb_cap_check(currentSpace(), cap, abi.FB_CAP_PROCESS, abi.FB_RIGHT_SEND);
    if (record == abi.FB_CAP_NO_OBJECT) return abi.FB_ERR_CAP;
    if (records[record].state == .alive) requestKill(records[record].thread);
    return 0;
}

/// Registros ocupados (vivos o zombis), para las pruebas.
pub fn recordsInUse() u64 {
    var count: u64 = 0;
    for (records) |record| {
        if (record.state != .free) count += 1;
    }
    return count;
}

/// El hilo del registro si su proceso vive, para las pruebas.
pub fn recordThread(record: u64) ?u64 {
    return if (records[record].state == .alive) records[record].thread else null;
}
