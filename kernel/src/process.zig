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

    var index: u64 = 1;
    while (index <= user_stack_pages) : (index += 1) {
        _ = mapZeroed(space, user_stack_top - index * page_size, abi.FB_PERM_READ_WRITE) orelse return false;
    }
    return true;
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
    // Quizá era el último que alcanzaba alguna región compartida.
    @import("region.zig").reclaim();
}

fn userMain(argument: u64) callconv(.c) void {
    abi.fb_enter_user(user_base, user_stack_top, argument);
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
    return startIn(target, space, argument);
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
fn startIn(target: u64, space: u64, argument: u64) ?u64 {
    const satp = paging.satpFor(abi.fb_uspace_root(space));
    const id = thread.spawnOn(target, userMain, argument, .off, satp) orelse {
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
pub fn spawnChild(
    parent: u64,
    program_cap: u64,
    proc_slot: u64,
    notify_slot: u64,
    entries: []const SpawnEntry,
    argument: u64,
) u64 {
    const object = abi.fb_cap_check(parent, program_cap, abi.FB_CAP_PROGRAM, abi.FB_RIGHT_SEND);
    if (object == abi.FB_CAP_NO_OBJECT) return abi.FB_ERR_CAP;
    const program = launchable[object] orelse return abi.FB_ERR_INVALID;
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
    const space = createSpace(program) orelse return abi.FB_ERR_BUSY;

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
    const id = startIn(thread.homeOf(thread.currentId()), space, argument) orelse {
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
