# AGENTS.md

Notes for AI coding agents (and humans) working on this repository.

## What this is

`ocaml-kvm` is a minimal x86 virtual machine monitor written in OCaml on top
of Linux KVM. It boots a 16-bit real-mode image directly (no BIOS/firmware),
drives the `KVM_RUN` loop from OCaml, and dispatches VM exits (PIO, MMIO,
halt, ...) in OCaml. The demo image prints "Hello from OCaml KVM!" to a
virtual COM1 port and halts.

## Environment

- This is a Nix box: **there is no opam and no system OCaml**. Everything
  happens inside `nix-shell shell.nix`.
- The toolchain comes from a **niv-pinned nixpkgs fork** (`nix/sources.json`,
  `owner: dimitrijer`, branch `oxcaml-janestreet-bonsai`) that provides the
  `oxcamlPackages` attribute set: `ocaml` (5.2.0+ox), `dune_3`, `core`,
  `async`, `core_unix`, `ppx_jane`, etc. Same mechanism as
  `~/git/bonsai-term-kuma`. Do not switch back to the channel nixpkgs —
  `oxcamlPackages` does not exist there.
- Code is **Jane Street style**: `open! Core` / `open! Async` (ppx_jane),
  `Or_error` at boundaries, `Async.Command` CLI. Dependencies: `core`,
  `async`, `core_unix`, `ppx_jane` only — no other opam packages without a
  strong reason (note: `futures` is *not* in the fork).
- `/dev/kvm` is present and world-accessible on the dev box (kernel 7.3.x,
  bare metal, VMX available).

## Build / run / verify loop

```sh
nix-shell shell.nix                 # enter the dev shell
dune build                          # build everything (incl. boot.bin)
dune exec src/main.exe -- check     # probe /dev/kvm capabilities
dune exec src/main.exe -- run       # boot the demo image
dune exec src/main.exe -- run -trace   # log every VM exit
dune exec src/main.exe -- dump-sregs    # fresh vCPU reset state
make demo                           # shortcut for the run above
```

**Verification = the demo works.** `make demo` must print
`Hello from OCaml KVM!` followed by `guest halted (HLT)`. There is no test
suite; run the demo after any change to stubs, bindings, or the run loop.

## Layout

| Path              | Role                                              |
|-------------------|---------------------------------------------------|
| `src/kvm_stubs.c` | C FFI: KVM ioctls, guest memory, run buffer, real-mode boot helper |
| `src/kvm.ml/i`    | OCaml bindings: `Exit` variant, IO/MMIO accessors, registers |
| `src/main.ml`     | CLI (`check`/`run`/`dump-sregs`) + exit dispatch loop |
| `boot/boot.S`     | 16-bit demo image, assembled by dune (`as --32` + `objcopy`) |

Guest RAM is anonymous `mmap`, registered as memslot 0 at guest physical 0.
The boot image (padded to 0x7C00 by `.org`) is loaded at physical 0 and the
vCPU is started at 0x7C00 via `Kvm.boot_real` (all segment bases 0, RIP =
entry) — this replaces the firmware reset vector.

## Hard-won pitfalls — do not regress these

1. **`KVM_RUN` must be issued with a zero ioctl argument** on kernel 7.x.
   Passing the run-buffer pointer yields `EINVAL`. (In `xioctl(fd, KVM_RUN, 0)`.)
2. **The run buffer must be an `mmap` of the vCPU fd** (`MAP_SHARED`, size
   from `KVM_GET_VCPU_MMAP_SIZE`). A heap buffer is invisible to the kernel
   and `KVM_RUN` fails. The buffer is a process-wide singleton → only one
   vCPU may run at a time; keep that limitation explicit if adding vCPUs.
3. **`KVM_GET_VCPU_MMAP_SIZE` is a `/dev/kvm` ioctl**, not a vCPU ioctl.
   It is queried once in `caml_kvm_create_vm` and cached.
4. **OCaml C-ABI types must match exactly**: OCaml `int` → `Int_val`
   (immediate), `int64` → `Int64_val` (boxed), `nativeint` → `Nativeint_val`
   (boxed). Using `Int64_val` on a plain `int` segfaults (it dereferences an
   immediate as a pointer). When adding an external, check the declared type
   against the macro used in C.
5. **Externals with more than 5 arguments** are rejected by ocamlopt; keep
   stub signatures at ≤ 5 args (or add an arity stub).
6. **`.mli` ordering**: a module must appear before it is referenced in
   signatures. And qualified lowercase vals are not valid match patterns —
   exit reasons are the `Exit` variant type for that reason.
7. **dune**: a directory holding both a library and an executable needs
   explicit `(modules ...)` fields in both stanzas (see `src/dune`).
8. KVM's vCPU reset state fetches at `0xFFFFFFF0` (`CS base=0xFFFF0000`,
   `sel=0xF000`); `boot_real` overrides segments to start at our entry.
   `dump-sregs` shows the raw state before overriding.
9. **Async shadows blocking `Printf`**: with `open! Async`, `Printf.printf`
   / `eprintf` / `fprintf` have type `` [> `Probably_should_not_use_blocking... ] ``
   (not callable). Use `Async.Print.printf` / `Print.eprintf` (non-blocking,
   from `async_unix`) or explicitly qualified `Core.Printf.eprintf`.
10. **`Async.Command` basic commands take `unit -> action`**: a param built
    with `let%map_open.Command x = flag ... and () = return () in fun () ->
    ...` captures flags in the closure; `fun ~x -> ...` does NOT typecheck
    against `basic_command`.
11. **Flags are single-dash JS style** (`-trace`, `-image`, ...). Bare flag
    names in `flag "trace"` are normalized to `-trace`; `--trace` is "unknown
    flag" unless the name itself carries the dashes.
12. **Core shadows the `unix` library's `Unix` module** (use `Core_unix`).
    That's why the `KVM_RUN` EINTR retry lives in the C stub, not OCaml.
13. **File I/O**: `In_channel.create` / `input_all` / `close` (the `stdio`
    package, re-exported by Base); `Sys.file_exists` under Async is Deferred
    and returns `` [`Yes | `No | `Unknown ] ``.
14. **`KVM_RUN` blocks the Async scheduler** (no `futures` thread pool in
    the fork). Fine while the program has a single unit of Async work; if
    that ever changes, offload the vCPU loop to a dedicated thread first.

## Style

- Match the existing style: thin wrappers, comments explaining *why*
  (especially around KVM quirks), no cleverness in the run loop.
- Exit-reason handling lives in `main.ml:exec`; payload accessors in
  `kvm.ml` are only valid immediately after the matching `vcpu_run`.
- Commit messages: lowercase imperative subject, body explaining the why.