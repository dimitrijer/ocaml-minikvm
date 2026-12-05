# ocaml-kvm

A minimal x86 virtual machine monitor written in OCaml, on top of Linux KVM.

It boots a 16-bit real-mode image directly (no BIOS, no firmware), drives the
`KVM_RUN` loop from OCaml, and handles the resulting VM exits (port I/O, MMIO,
halt, shutdown, ...) in OCaml code.

```
$ nix-shell
$ dune build
$ dune exec src/main.exe -- check
$ dune exec src/main.exe -- run          # boots the demo image
Hello from OCaml KVM!

ocaml-kvm: guest halted (HLT) after 27 exits
```

## Layout

| Path              | Purpose                                              |
|-------------------|------------------------------------------------------|
| `src/kvm_stubs.c` | C FFI: KVM ioctls, guest memory, run-buffer access  |
| `src/kvm.ml/i`    | OCaml bindings (`Vm`, `Vcpu`, run loop, exits)      |
| `src/main.ml`     | CLI: `check`, `run`, `dump-sregs`                   |
| `boot/boot.S`     | 16-bit demo image: writes to COM1, then `hlt`       |

## How it works

1. `open /dev/kvm`, `KVM_CREATE_VM`, `KVM_CREATE_VCPU`.
2. Guest RAM is plain anonymous `mmap`; it is registered as memslot 0 at
   guest physical address 0 via `KVM_SET_USER_MEMORY_REGION` (KVM pins the
   pages itself, so no OCaml marshalling is involved).
3. The boot image is written into guest memory and the vCPU is arranged to
   start fetching at the entry point (`Kvm.boot_real`: all segment bases 0,
   `RIP = entry`) — this replaces the usual BIOS/firmware reset vector.
4. `KVM_RUN` in a loop. Each exit is dispatched:
   - `KVM_EXIT_IO` — `out` to COM1 (0x3F8) is printed to stdout; `in` gets
     zeros back.
   - `KVM_EXIT_MMIO` — logged (no devices are mapped).
   - `KVM_EXIT_HLT` / `KVM_EXIT_SHUTDOWN` — the run loop stops.
   - Everything else is reported and stops the loop (except `EINTR`, which
     is retried).

## Usage

```
ocaml-kvm check                      # probe /dev/kvm capabilities
ocaml-kvm run                        # boot the default demo image
ocaml-kvm run --image FILE           # boot a custom image
ocaml-kvm run --entry 0x7C00         # entry point (default 0x7C00)
ocaml-kvm run --ram 32               # guest RAM in MiB (default 16)
ocaml-kvm run --trace                # log every VM exit
ocaml-kvm run --max-exits N          # bail out after N exits (default 100k)
ocaml-kvm dump-sregs                 # dump a fresh vCPU's reset state
```

## Notes and limitations

- Single vCPU, single thread: the C stubs keep one shared `struct kvm_run`
  buffer for the whole process.
- No in-kernel irqchip/PIT, no timers, no disk — enough for PIO-driven
  images like the demo boot sector.
- Built against the split KVM uapi headers (`<linux/kvm.h>` +
  `<asm/kvm.h>`) of kernel 7.x; the ioctls used are long-stable ABI.
- The demo image is assembled with `as --32` + `objcopy` by dune (see
  `boot/dune`).

### Kernel quirks observed on 7.3.x (Arch)

- The vCPU run buffer **must** be an `mmap` of the vCPU fd — a plain heap
  buffer is invisible to the kernel (`KVM_RUN` then fails with `EINVAL`).
- `KVM_RUN` must be issued with a **zero** ioctl argument on this kernel;
  passing the run-buffer pointer yields `EINVAL`.
- KVM's vCPU reset state fetches at `0xFFFFFFF0` with `CS base=0xFFFF0000,
  sel=0xF000` (see `dump-sregs`); `Kvm.boot_real` overrides segments so the
  vCPU starts straight at our entry point with no firmware.