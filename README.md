# Note

This was all done by Qwen4 35B A3B. Everything below this line is AI generated.

# ocaml-kvm

A tiny x86 "computer" written in OCaml, running inside your computer with
help from Linux. It boots a 16-bit program out of nothing, watches that
program type a message, and prints it:

```
$ make demo
Hello from OCaml KVM!

ocaml-kvm: guest halted (HLT) after 24 exits
```

## How the demo works, in plain terms

Modern CPUs have a hardware feature that lets Linux build *virtual*
computers: each virtual machine gets its own fake CPU, its own fake memory,
and the real CPU faithfully executes whatever you put there. Linux exposes
this through a device file, `/dev/kvm`. That's the whole trick — we're not
*emulating* an x86 machine instruction by instruction; we're asking the real
hardware to run a guest, and interrupting at interesting moments.

Here's what happens, step by step:

1. **Ask the kernel for a machine.** We open `/dev/kvm` and create a VM —
   one virtual CPU and 16 MB of virtual memory (an ordinary chunk of our
   process's memory, which the kernel pins and treats as the guest's RAM).

2. **Write a program into its memory.** We copy a small 16-bit x86 program
   (the "boot image", `boot/boot.S`) into the guest's memory at the classic
   address `0x7C00` — the same spot a real BIOS would load a boot sector to.
   The program does one thing: it writes the characters of
   *"Hello from OCaml KVM!"* one at a time to the machine's serial port
   (COM1, I/O port `0x3F8`), then executes `HLT` — the "do nothing forever"
   instruction.

3. **Skip the opening ceremony.** A real PC starts by running BIOS firmware,
   which eventually finds and runs a boot program. KVM has no BIOS, so we do
   what the firmware would do ourselves: we point the virtual CPU directly at
   our program (set the segment bases to zero and the instruction pointer to
   `0x7C00`). The machine now "powers on" straight into our code.

4. **Press run — and wait to be tapped on the shoulder.** We tell the kernel
   `KVM_RUN`, and the virtual CPU starts executing our program inside the
   real CPU. It runs at full speed... until it does something we asked to be
   told about. Writing to a port that no device has claimed is such a
   moment: the kernel *pauses the whole machine* and hands control back to
   our OCaml program with a note: *"the guest wrote the byte 'H' to port
   0x3F8."*

5. **React, then press run again.** Our OCaml run loop reads that note,
   prints `H` to your terminal, and calls `KVM_RUN` again. The guest resumes
   exactly where it stopped and doesn't even know it was interrupted.

   Steps 4–5 repeat once per character — you're watching a conversation
   through a two-way window: the guest knocks (port write), we answer (print),
   the guest carries on. Run with `-trace` and you'll see every single knock.

6. **The end.** After the last `!`, the guest executes `HLT`. The kernel
   returns control one final time (`KVM_EXIT_HLT`), our loop prints
   *"guest halted"*, and we shut the machine down by exiting.

That's the entire emulator: about 350 lines of C to speak the kernel's KVM
dialect, and about 400 lines of OCaml for the bindings, the run loop, and the
reactions. The interesting part is that the "emulator" is really a *referee*:
the hardware does the running, and we only intervene at the moments the
kernel reports.

## Try it yourself

```sh
nix-shell shell.nix                 # niv-pinned toolchain: OCaml + Core/Async + dune
dune build                          # builds the emulator and the boot image
dune exec src/main.exe -- check     # "is KVM available? what can it do?"
dune exec src/main.exe -- run       # boot the demo image
dune exec src/main.exe -- run -trace   # watch every VM exit
dune exec src/main.exe -- dump-sregs    # peek at a fresh vCPU's state
dune exec src/main.exe -- run -help # all flags (JS style: single dash)
```

## Under the hood

The OCaml side is Jane Street style: `open! Core` / `open! Async`, `Or_error`
at the boundaries, and the CLI is an `Async.Command` group (`check`, `run`,
`dump-sregs`). The run loop is an Async state machine — one `KVM_RUN` per
step, exit dispatch in between. Note that `KVM_RUN` is a blocking ioctl and
our toolchain has no thread-pool package, so it runs inline on the scheduler
thread; that is fine while the program does exactly one unit of Async work,
but the vCPU loop should be offloaded to a dedicated thread before anything
concurrent is added. Output goes through `Async.Print` (the non-blocking
`Printf` is deliberately shadowed under Async).

| Path              | Role                                              |
|-------------------|---------------------------------------------------|
| `src/kvm_stubs.c` | C FFI: KVM ioctls, guest memory, run-buffer access, real-mode boot helper |
| `src/kvm.ml/i`    | OCaml bindings: `Exit` variant, IO/MMIO accessors, registers |
| `src/main.ml`     | CLI (`check`/`run`/`dump-sregs`) + the exit-dispatch loop |
| `boot/boot.S`     | 16-bit demo image, assembled by dune (`as --32` + `objcopy`) |

The run loop (`main.ml:exec`) dispatches each exit: `KVM_EXIT_IO` is printed
(for COM1) or answered with zeros, `KVM_EXIT_MMIO` is logged (no devices are
mapped), `EINTR` is retried, and anything fatal (`SHUTDOWN`,
`INTERNAL_ERROR`, `FAIL_ENTRY`) stops the loop. `Kvm.boot_real` is what
replaces the missing BIOS: it zeroes every segment base and sets `RIP` to the
entry point.

### Kernel quirks worth knowing (observed on 7.3.x)

- The vCPU run buffer must be an `mmap` of the vCPU fd — a plain heap buffer
  is invisible to the kernel and `KVM_RUN` fails with `EINVAL`.
- `KVM_RUN` must be issued with a **zero** ioctl argument on this kernel;
  passing the run-buffer pointer yields `EINVAL`.
- KVM resets vCPUs to fetch at `0xFFFFFFF0` (`CS base=0xFFFF0000`);
  `boot_real` overrides that so we start at our own entry point.

## Notes and limitations

- Single vCPU, single thread: the C stubs keep one shared `struct kvm_run`
  buffer for the whole process.
- No in-kernel irqchip/PIT, no timers, no disk — enough for PIO-driven
  images like the demo.
- Built against the split KVM uapi headers (`<linux/kvm.h>` +
  `<asm/kvm.h>`) of kernel 7.x; the ioctls used are long-stable ABI.
- See `AGENTS.md` for build/test instructions and the pitfalls list.
