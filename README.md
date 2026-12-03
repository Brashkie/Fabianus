<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="media/header-dark.png">
    <img src="media/header-light.png" alt="Fabianus" width="600">
  </picture>
</p>

# Fabianus

A RISC-V kernel written from scratch, with formally verified core components
in SPARK/Ada, multicore support, and capability-based IPC.

Fabianus aims to be an evolution of the ideas behind Linux, built around
three requirements for every important design decision:

1. **Mathematical foundation:** correctness and complexity arguments.
2. **Verification:** a clear statement of what is *proved* (GNATprove, as a
   mandatory gate before compiling) and what is only *tested*.
3. **Experimental evidence:** measured performance, compared against Linux on
   the same emulated machine.

All kernel code is original. Linux is used only as a point of comparison.

## Status

Milestone 44 of an ongoing series. The kernel runs on QEMU `virt`
(rv64imac), up to 4 harts, without any firmware (`-bios none`).

- **Memory:** physical frame allocator proven in SPARK, Sv39 paging, PMP.
- **Processes:** user-mode processes in isolated address spaces;
  destroying a process costs in proportion to what it owns. A process can be
  killed at any moment, even while it waits forever for a message. A
  process can create others if it holds a capability for the program, give
  them part of its own capabilities, learn how they ended and kill them; a
  dead child stays as a zombie until nobody names it, as in Linux until
  `waitpid`.
- **Programs from files:** a process can read an ELF executable from the
  file system and launch it, like `execve`, if it holds the loader
  capability. The kernel copies the headers before looking at them and
  loads only what a SPARK checker accepts, proved to keep every segment
  inside the image window, never overlapping another, never writable and
  executable at once, with its bytes inside the file and the entry point in
  code. Programs can have writable globals (`.data`, `.bss`).
- **Shared program code:** a checked ELF can be kept in a sealed image, a
  region the kernel fills once and nobody can write again. Every process
  launched from it maps the same code and constant pages, and copies only
  its data. Proved in SPARK: no address space can write a sealed page, only
  sealed pages of a region can be executable, and no device can reach them
  by DMA. Holding an image capability lets a process launch that program,
  and nothing else.
- **Demand paging:** the stack (16 pages) and the `.bss` pages of a process
  are reserved, not mapped, and each page arrives cleared to zero on its
  first access, from the program or from a system call that reads it. A
  process pays only for the pages it touches. A SPARK unit decides which
  faulting addresses get a page, proved to answer exactly for the reserves
  of that space, which are aligned, inside the user window and never
  overlap.
- **Shared memory:** regions that several processes can map, read-only or
  read-write. Isolation is proved in SPARK: two address spaces only reach
  the same frame if it belongs to a region both have joined.
- **Authority:** capabilities for console, IPC endpoints, devices and shared
  regions. Each device page (UART, disk) belongs to at most one process at a
  time, proved in SPARK. Capabilities can carry a badge that only the kernel
  sets; a server receives the sender's badge with every message. A process
  cannot forge a badge: the only way to get a new one is to create a child
  from an endpoint it may grant, and then the kernel picks it from a counter
  that only goes up. SPARK proves that such a badge was never carried by any
  capability before, so a server never mistakes a new client for one that
  left.
- **IPC:** synchronous send/recv, call/reply, reply_recv and deferred replies,
  with direct CPU hand-off between client and server.
- **Scheduler** (proved in SPARK):
  - strict priority on 4 levels with real-time budgets and overrun debt;
  - no ready thread starves;
  - an adaptive quantum;
  - context donation along call chains.
- **Multicore:**
  - one scheduler model per hart;
  - a global lock plus one lock per hart, and inter-hart interrupts;
  - priority inheritance across harts. The inheritance rule ("no server runs
    with less urgency than a client waiting for its reply") is proved in
    SPARK and checked on every system call in Debug builds. Cross-hart calls
    and replies wake the other side and update inheritance in a single proved
    operation that preserves the rule for every thread.
- **Sleeping:** `sleep_until`, with a proof that no thread wakes before its
  deadline.
- **Drivers** (Rust, as user processes):
  - a UART driver;
  - a virtio-blk disk driver that moves data by DMA straight into memory it
    shares with its clients. The kernel only gives it the physical address
    of pages of regions it has joined (proved in SPARK), and resets the disk
    if the driver dies, before freeing its memory.

- **Storage:** a virtio-blk disk. Clients call the driver with an operation,
  a sector and a page of the region they share with it; the data never
  passes through the kernel.
- **Files:** a minimal file system served by a user process in Rust: 64
  entries (files of up to 64 KiB and directories), reached by paths such as
  `/docs/notes/a`, with rename across directories. Every decision about the
  on-disk format is taken by a SPARK package linked into that server, proved
  to never give one block to two files, to keep names unique in each
  directory, to never let the directory tree form a cycle, and to mount only
  a valid disk. File data moves by DMA straight between the disk and the
  client.
- **Handles:** a handle is a small number that the file system server gives
  to one client, like a Linux file descriptor, and that is worth nothing to
  any other client. The server tells clients apart by a badge that only the
  kernel puts on capabilities and delivers with every message. Behind each
  handle is the generation of the table entry it names: deleting raises it,
  so a handle open on a deleted file answers `STALE`, even after another
  file takes its entry. SPARK proves that no operation lowers a generation,
  that a client only reaches what it opened itself, and that no request
  changes another client's handles. When the last capability carrying a
  client's badge disappears, because the client deleted it or died, the
  kernel tells the server, which releases everything that client had
  open, as Linux closes a process's descriptors when it exits. SPARK
  proves that no such notice is ever lost or raised too early.
- **Power cuts:** every file system operation is atomic. Rewrites go to a
  free block (copy on write), data reaches the disk before the table that
  names it, and each operation (rename across directories included)
  changes one table entry inside one sector. SPARK proves that the block
  being written belongs to no file of the table on disk. Each boot cuts the
  power at every sector of a test workload (467 cuts) and checks that the
  disk holds the state before or after the interrupted operation, down to
  the entry and generation of every file.

## Verification

- **Proofs:** GNATprove proves 3286 checks over the whole SPARK code base,
  with nothing left unproved. The proof runs before every build, and a
  failure stops it.
- **Self-tests:** 161 tests run on every boot, with 1 and with 4 harts, in
  Debug and in optimized builds, and under stress with several QEMU
  instances at once.
- **Mutation testing:** every milestone breaks its own code and
  specification on purpose and checks that the proofs or the tests reject
  each mutation. Survivors are listed in the changelog.

Every milestone is documented in [CHANGELOG.md](CHANGELOG.md), with its
design, measurements, verification results, mutation testing and known
limits.

## Measurements against Linux

Same QEMU machine, `-icount shift=0,sleep=off`. Times are virtual-clock
nanoseconds, which count instructions across the whole machine. The figures
are the median of 5 runs, measured at milestone 33 against Linux 6.12 with
4 harts.

| Operation | Fabianus | Linux |
|---|---|---|
| Round trip, same hart | 1989 (call) | 12660 (futex) |
| Round trip, across harts | 4970 (call) | 25283 (futex) |
| Wake the other hart | 2348 | 12534 (futex) |
| Inversion across harts: server starts running | 9335 (inheritance) | 54744 (futex PI) |
| 4 KiB to another hart and a sum back | 11134 (shared region) | 29709 (shared memory and futex) |
| The same, copying | 623556 (IPC, 32 bytes per call) | 32634 (pipe) |
| Create and map 64 KiB, writing its 16 pages | 17800 | 92500 (`mmap` and page faults) |
| Look up a path of one name, no disk (milestone 38) | 3891 | 4914 (`stat`, cached) |
| Look up a path of 4 names, no disk (milestone 38) | 5674 | 5915 (`stat`, cached) |
| Open and close, path of one name (milestone 39) | 6667 (`LOOKUP` + `CLOSE`) | 7873 (`open` + `close`) |
| Open and close, path of 4 names (milestone 39) | 8503 (`LOOKUP` + `CLOSE`) | 8804 (`open` + `close`) |
| Use a handle without the disk (milestone 39) | 2785 (`STAT`) | 1661 (`fstat`) |
| A process with 16 handles exits, until the other side knows (milestone 40) | 9970 | 79409 (`_exit` until `waitpid`) |
| Create a child that exits at once and wait for it (milestone 41) | 10943 | 884435 (`fork` + `execve` + `waitpid`), 238798 (`posix_spawn`) |
| Launch a 12720-byte static ELF already read from a file, and wait for it (milestone 42) | 18239 | 238798 (`posix_spawn` of a static ELF in the page cache) |
| Launch the same ELF from a sealed image, and wait for it (milestone 43) | 14056 | 238798 (`posix_spawn`) |

Fabianus moves bulk data through shared regions; its IPC carries 32 bytes
per message and has no bulk copy, which is why copying is slow.

A 4 KiB disk read or write costs about 5,200 instructions of the whole
machine (client, kernel and driver; milestone 34). Disk latency cannot be
measured reliably in QEMU, and in this setup Linux does not let user mode
read the instruction counter, so there is no Linux figure for the disk.

Fabianus scans its 64-entry table for each name of a path (5150 ns for a
name in the last entry), while Linux uses a hashed name cache whose cost
does not grow with the directory: each extra name of a path costs Fabianus
about 590 ns and Linux about 330 ns. Opening and closing costs Fabianus two
round trips to the file system server, still a little less than `open` and
`close` in Linux; using a handle costs one round trip, 1.7 times a Linux
`fstat`, which does not leave the process. Renaming a file across directories costs Fabianus about
13,300 instructions including the table write to disk; Linux takes
15,617 ns in memory, without touching a disk.
Reading 4 KiB of a file through the file system server costs about 8,300
instructions, about 3,100 more than a raw disk read. Rewriting 4 KiB of a
file with copy on write (milestone 36) costs about 14,200 instructions.
When a process exits, the Linux figure is dominated by tearing down a
forked process (16 open descriptors made no visible difference), while a
Fabianus process is much smaller; in Fabianus, 16 open handles add about
870 ns to the exit (9100 ns with none). Creating a process costs Fabianus
one system call that maps a small image and copies capabilities; Linux
duplicates the parent (`fork`) or not (`posix_spawn`), and then `execve`
loads an ELF file and sets up a full process. Launching an ELF costs
Fabianus about 7,300 ns more than a built-in image: checking the headers,
and the code, constant and data pages to map and fill. From a sealed image
it costs about 3,100 ns more than a built-in image: the code and constants
are mapped, not copied, and only the data page is copied. Since milestone
44 the stack and `.bss` arrive on first access, so a child that exits at
once clears only the pages it touches. Rows from milestone 40 on were
measured again at milestone 42, after unrolling the kernel's `memcpy` and
`memset`, and the last four at milestone 44.

These are emulator measurements, not real hardware.

## Languages

| Language | Role |
|---|---|
| Zig | Kernel core |
| Ada/SPARK | Formally verified components (scheduler, IPC, capabilities, memory, inheritance, file system format, file handles, ELF loading) |
| Assembly | Boot, traps, context switch |
| Rust | UART and disk drivers, file system server (user processes) |
| C | Common ABI header and Linux comparison programs |
| D, VHDL | Planned |

## Layout

```
kernel/
  arch/riscv64/   boot, traps, context switch, user programs for tests
  abi/            fabianus.h, the ABI shared by all languages
  src/            kernel core (Zig) and self-tests
  spark/src/      SPARK packages and their proofs
  drivers/uart/   UART driver (Rust)
  drivers/disk/   virtio-blk disk driver (Rust)
  servers/fs/     file system server (Rust, with the SPARK core linked in)
  lib/fb_user/    system calls for user programs in Rust
  tests/          test programs in Rust (file system checks, power cuts,
                  launching processes, a program loaded from a file)
  tools/          ABI generator, test disk generator (mkdisk) and Linux
                  comparison tools
CHANGELOG.md      milestone-by-milestone record
```

## Building and running

Requirements:

- Zig 0.14.1
- Alire, with GNAT and GNATprove (for the SPARK library and its proofs)
- `rustc` with the `riscv64imac-unknown-none-elf` target
- `qemu-system-riscv64`

From `kernel/`:

```
zig build run                     # build (proofs first) and boot in QEMU, 1 hart,
                                  # with a generated 2 MiB test disk (snapshot=on)
zig build run -Dsmp=4             # 4 harts
zig build run -Drelease           # optimized build
zig build run -Drelease -Dbench=true   # benchmark instead of self-tests, with -icount
```

Useful options: `-Dqemu=<path>`, `-Dalr=<path>`, `-Drustc=<path>`.

A successful boot runs every self-test and ends with `boot: ok`.

## License

Fabianus is free software: you can redistribute it and/or modify it under
the terms of the GNU General Public License as published by the Free Software
Foundation, either version 3 of the License, or (at your option) any later
version (`GPL-3.0-or-later`). See [LICENSE](LICENSE).

Every source file carries the line
`SPDX-License-Identifier: GPL-3.0-or-later`, so the license travels with it.

It is distributed in the hope that it will be useful, but WITHOUT ANY
WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR
A PARTICULAR PURPOSE. See the GNU General Public License for more details.
