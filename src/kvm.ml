open! Core
(* Minimal OCaml bindings for the Linux KVM API (x86).  See kvm.mli. *)

(* ------------------------------------------------------------------ *)
(* raw externals                                                       *)
(* ------------------------------------------------------------------ *)

external kvm_open : unit -> int = "caml_kvm_open"
external kvm_api_version : int -> int = "caml_kvm_api_version"
external kvm_check_extension : int -> int -> int = "caml_kvm_check_extension"
external kvm_vcpu_mmap_size : int -> int = "caml_kvm_vcpu_mmap_size"
external kvm_create_vm : int -> int = "caml_kvm_create_vm"
external kvm_create_vcpu : int -> int -> int = "caml_kvm_create_vcpu"

external kvm_set_memslot :
  int -> int -> int64 -> int64 -> nativeint -> unit
  = "caml_kvm_set_memslot"

external kvm_alloc_guest_mem : int64 -> nativeint = "caml_kvm_alloc_guest_mem"

external kvm_guest_write : nativeint -> int -> Bytes.t -> int -> unit
  = "caml_kvm_guest_write"

external kvm_guest_read : nativeint -> int -> int -> Bytes.t
  = "caml_kvm_guest_read"

external kvm_vcpu_run : int -> int = "caml_kvm_vcpu_run"
external kvm_debug_dump_sregs : int -> unit = "caml_kvm_debug_dump_sregs"

external kvm_run_io_direction : unit -> int = "caml_kvm_run_io_direction"
external kvm_run_io_size : unit -> int = "caml_kvm_run_io_size"
external kvm_run_io_port : unit -> int = "caml_kvm_run_io_port"
external kvm_run_io_count : unit -> int = "caml_kvm_run_io_count"
external kvm_run_io_data_offset : unit -> int = "caml_kvm_run_io_data_offset"
external kvm_run_read : int -> int -> Bytes.t = "caml_kvm_run_read"
external kvm_run_write : int -> Bytes.t -> int -> unit = "caml_kvm_run_write"

external kvm_mmio_addr : unit -> int64 = "caml_kvm_mmio_addr"
external kvm_mmio_len : unit -> int = "caml_kvm_mmio_len"
external kvm_mmio_is_write : unit -> bool = "caml_kvm_mmio_is_write"
external kvm_mmio_data : unit -> Bytes.t = "caml_kvm_mmio_data"
external kvm_mmio_set_data : Bytes.t -> int -> unit = "caml_kvm_mmio_set_data"

external kvm_internal_suberror : unit -> int = "caml_kvm_internal_suberror"
external kvm_fail_entry_reason : unit -> int64 = "caml_kvm_fail_entry_reason"

external kvm_regs_size : unit -> int = "caml_kvm_regs_size"
external kvm_get_regs : int -> Bytes.t = "caml_kvm_get_regs"
external kvm_set_regs : int -> Bytes.t -> unit = "caml_kvm_set_regs"
external kvm_sregs_size : unit -> int = "caml_kvm_sregs_size"
external kvm_get_sregs : int -> Bytes.t = "caml_kvm_get_sregs"
external kvm_set_sregs : int -> Bytes.t -> unit = "caml_kvm_set_sregs"

external kvm_boot_real : int -> int64 -> unit = "caml_kvm_boot_real"

(* ------------------------------------------------------------------ *)
(* /dev/kvm                                                            *)
(* ------------------------------------------------------------------ *)

let open_kvm () = kvm_open ()
let api_version fd = kvm_api_version fd
let check_extension fd ext = kvm_check_extension fd ext
let vcpu_mmap_size fd = kvm_vcpu_mmap_size fd

(* ------------------------------------------------------------------ *)
(* VMs and vCPUs                                                       *)
(* ------------------------------------------------------------------ *)

type vm = { vm_fd : int }
type vcpu = { vcpu_fd : int }

let create_vm kvm_fd = { vm_fd = kvm_create_vm kvm_fd }

let create_vcpu vm id = { vcpu_fd = kvm_create_vcpu vm.vm_fd id }

let set_memslot vm ~slot ~guest_phys_addr ~size ~host_addr =
  kvm_set_memslot vm.vm_fd slot guest_phys_addr size host_addr

(* ------------------------------------------------------------------ *)
(* guest memory                                                        *)
(* ------------------------------------------------------------------ *)

let alloc_guest_mem size = kvm_alloc_guest_mem size
let guest_write addr off buf len = kvm_guest_write addr off buf len
let guest_read addr off len = kvm_guest_read addr off len

(* ------------------------------------------------------------------ *)
(* run loop                                                            *)
(* ------------------------------------------------------------------ *)

module Exit = struct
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

  let decode = function
    | 0 -> Unknown
    | 1 -> Exception
    | 2 -> Io
    | 5 -> Hlt
    | 6 -> Mmio
    | 8 -> Shutdown
    | 9 -> Fail_entry
    | 17 -> Internal_error
    | n -> Other n

  let name = function
    | Unknown -> "UNKNOWN"
    | Exception -> "EXCEPTION"
    | Io -> "IO"
    | Hlt -> "HLT"
    | Mmio -> "MMIO"
    | Shutdown -> "SHUTDOWN"
    | Fail_entry -> "FAIL_ENTRY"
    | Internal_error -> "INTERNAL_ERROR"
    | Other n -> Printf.sprintf "EXIT #%d" n
end

(* EINTR is absorbed by the C stub (it retries KVM_RUN there). *)
let vcpu_run vcpu = Exit.decode (kvm_vcpu_run vcpu.vcpu_fd)

let vcpu_debug_dump_sregs vcpu = kvm_debug_dump_sregs vcpu.vcpu_fd

(* ------------------------------------------------------------------ *)
(* KVM_EXIT_IO payload                                                 *)
(* ------------------------------------------------------------------ *)

let io_dir_in = 0
let io_dir_out = 1

let io_direction () = kvm_run_io_direction ()
let io_size () = kvm_run_io_size ()
let io_port () = kvm_run_io_port ()
let io_count () = kvm_run_io_count ()
let io_data_offset () = kvm_run_io_data_offset ()
let run_read off len = kvm_run_read off len
let run_write off buf len = kvm_run_write off buf len

(* ------------------------------------------------------------------ *)
(* KVM_EXIT_MMIO payload                                               *)
(* ------------------------------------------------------------------ *)

let mmio_addr () = kvm_mmio_addr ()
let mmio_len () = kvm_mmio_len ()
let mmio_is_write () = kvm_mmio_is_write ()
let mmio_data () = kvm_mmio_data ()
let mmio_set_data buf len = kvm_mmio_set_data buf len

(* ------------------------------------------------------------------ *)
(* other exit payloads                                                 *)
(* ------------------------------------------------------------------ *)

let internal_suberror () = kvm_internal_suberror ()
let fail_entry_reason () = kvm_fail_entry_reason ()

(* ------------------------------------------------------------------ *)
(* registers                                                           *)
(* ------------------------------------------------------------------ *)

let regs_size () = kvm_regs_size ()
let get_regs vcpu = kvm_get_regs vcpu.vcpu_fd
let set_regs vcpu buf = kvm_set_regs vcpu.vcpu_fd buf
let sregs_size () = kvm_sregs_size ()
let get_sregs vcpu = kvm_get_sregs vcpu.vcpu_fd
let set_sregs vcpu buf = kvm_set_sregs vcpu.vcpu_fd buf

(* ------------------------------------------------------------------ *)
(* boot helper                                                         *)
(* ------------------------------------------------------------------ *)

let boot_real vcpu entry = kvm_boot_real vcpu.vcpu_fd entry

(* ------------------------------------------------------------------ *)
(* capability constants (from <linux/kvm.h>)                           *)
(* ------------------------------------------------------------------ *)

let cap_irqchip = 0
let cap_hlt = 1
let cap_user_memory = 3
let cap_pit = 11
let cap_pit2 = 33
let cap_irqfd = 32