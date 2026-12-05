open! Core
(** Minimal OCaml bindings for the Linux KVM API (x86).

    The bindings are deliberately thin and mirror the ioctls one-to-one:
    [open_kvm] -> [create_vm] -> [create_vcpu] -> [vcpu_run].  After each
    [vcpu_run], the exit-specific payload (PIO string, MMIO access, ...) is
    read back through the accessor functions; they are only valid until the
    next call to [vcpu_run].

    Only a single vCPU can run at a time: the C stubs keep one shared
    [struct kvm_run] buffer for the whole process. *)

(** {1 /dev/kvm} *)

val open_kvm : unit -> int
(** Opens [/dev/kvm] read-write and returns the file descriptor.
    Raises [Unix_error] if KVM is unavailable. *)

val api_version : int -> int
(** [api_version fd] returns the KVM API version (currently 12). *)

val check_extension : int -> int -> int
(** [check_extension fd ext] returns > 0 if capability [ext] is supported. *)

val vcpu_mmap_size : int -> int
(** [vcpu_mmap_size fd] returns the required size of the [struct kvm_run]
    buffer, in bytes. *)

(** {1 VMs and vCPUs} *)

type vm

type vcpu

val create_vm : int -> vm
(** [create_vm kvm_fd] creates a VM (issues [KVM_CREATE_VM]). *)

val create_vcpu : vm -> int -> vcpu
(** [create_vcpu vm id] creates vCPU [id] (issues [KVM_CREATE_VCPU]). *)

val set_memslot :
     vm
  -> slot:int
  -> guest_phys_addr:int64
  -> size:int64
  -> host_addr:nativeint
  -> unit
(** [set_memslot vm ~slot ~guest_phys_addr ~size ~host_addr] maps the guest
    physical address range [[guest_phys_addr, guest_phys_addr + size)] to the
    host memory at [host_addr] (issues [KVM_SET_USER_MEMORY_REGION], with no
    region flags). *)

(** {1 Guest memory} *)

val alloc_guest_mem : int64 -> nativeint
(** [alloc_guest_mem size] mmaps [size] bytes of anonymous host memory and
    returns its address; use it as [host_addr] in [set_memslot].  The memory
    is never freed (the process lifetime is the VM lifetime). *)

val guest_write : nativeint -> int -> Bytes.t -> int -> unit
(** [guest_write addr off buf len] copies [len] bytes from [buf] into guest
    memory at [addr + off]. *)

val guest_read : nativeint -> int -> int -> Bytes.t
(** [guest_read addr off len] reads [len] bytes of guest memory into a fresh
    [Bytes.t]. *)

(** {1 The run loop} *)

(** Exit reasons ([vcpu_run] return values). *)
module Exit : sig
  type t =
    | Unknown
    | Exception
    | Io
    | Hlt
    | Mmio
    | Shutdown
    | Fail_entry
    | Internal_error
    | Other of int

  val decode : int -> t
  val name : t -> string
end

val vcpu_run : vcpu -> Exit.t
(** [vcpu_run vcpu] issues [KVM_RUN] and returns the exit reason.  [EINTR]
    is retried internally, so it never surfaces. *)

val vcpu_debug_dump_sregs : vcpu -> unit
(** Prints the current segment/control-register state to stderr.  Debugging
    aid. *)

(** {1 KVM_EXIT_IO payload}

    Valid only immediately after a [vcpu_run] that returned [Exit.Io]. *)

val io_dir_in : int
val io_dir_out : int

val io_direction : unit -> int
val io_size : unit -> int
val io_port : unit -> int
val io_count : unit -> int
val io_data_offset : unit -> int
(** Offset of the PIO string data relative to the start of the run buffer. *)

val run_read : int -> int -> Bytes.t
(** [run_read off len] copies [len] bytes out of the run buffer at [off]. *)

val run_write : int -> Bytes.t -> int -> unit
(** [run_write off buf len] copies [len] bytes of [buf] into the run buffer
    at [off] (used to answer [io_dir_in]). *)

(** {1 KVM_EXIT_MMIO payload} *)

val mmio_addr : unit -> int64
val mmio_len : unit -> int
val mmio_is_write : unit -> bool
val mmio_data : unit -> Bytes.t
val mmio_set_data : Bytes.t -> int -> unit

(** {1 Other exit payloads} *)

val internal_suberror : unit -> int
val fail_entry_reason : unit -> int64

(** {1 Registers} *)

val regs_size : unit -> int
val get_regs : vcpu -> Bytes.t
val set_regs : vcpu -> Bytes.t -> unit

val sregs_size : unit -> int
val get_sregs : vcpu -> Bytes.t
val set_sregs : vcpu -> Bytes.t -> unit

(** {1 Boot helper} *)

val boot_real : vcpu -> int64 -> unit
(** [boot_real vcpu entry] arranges for the vCPU to start fetching
    instructions at physical address [entry] in real mode, with all segment
    bases at 0 (no firmware involved). *)

(** {1 Capability constants} *)

val cap_irqchip : int
val cap_hlt : int
val cap_user_memory : int
val cap_pit : int
val cap_pit2 : int
val cap_irqfd : int