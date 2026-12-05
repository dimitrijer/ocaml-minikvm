(*
 * ocaml-kvm -- a minimal x86 virtual machine monitor on top of Linux KVM.
 *
 * Subcommands:
 *   check            probe /dev/kvm and print capabilities
 *   run [options]    boot an image in real mode and drive the run loop
 *   dump-sregs       create a vCPU and dump its reset segment state
 *)

open Kvm

(* ------------------------------------------------------------------ *)

let usage () =
  Printf.eprintf
    "Usage:\n\
     \x20 ocaml-kvm check\n\
     \x20 ocaml-kvm run [--image FILE] [--entry HEX] [--ram MIB]\n\
     \x20          [--trace] [--max-exits N]\n\
     \x20 ocaml-kvm dump-sregs\n";
  exit 2

(* Where to look for the default boot image, relative to the cwd. *)
let default_images =
  [ "boot.bin"; "boot/boot.bin"; "_build/default/boot/boot.bin" ]

let find_default_image () = List.find_opt Sys.file_exists default_images

let read_file path =
  let ic = open_in_bin path in
  let n = in_channel_length ic in
  let s = really_input_string ic n in
  close_in ic;
  s

(* ------------------------------------------------------------------ *)
(* check                                                               *)
(* ------------------------------------------------------------------ *)

let cmd_check () =
  let fd = open_kvm () in
  Printf.printf "/dev/kvm:        opened (fd %d)\n" fd;
  Printf.printf "API version:     %d\n" (api_version fd);
  Printf.printf "vcpu mmap size:  %d bytes\n" (vcpu_mmap_size fd);
  let caps =
    [ ("IRQCHIP", cap_irqchip)
    ; ("HLT", cap_hlt)
    ; ("USER_MEMORY", cap_user_memory)
    ; ("IRQFD", cap_irqfd)
    ; ("PIT", cap_pit)
    ; ("PIT2", cap_pit2)
    ]
  in
  List.iter
    (fun (name, id) ->
      Printf.printf "cap %-14s (%2d): %s\n" name id
        (if check_extension fd id > 0 then "yes" else "no"))
    caps

(* ------------------------------------------------------------------ *)
(* dump-sregs                                                          *)
(* ------------------------------------------------------------------ *)

let cmd_dump_sregs () =
  let fd = open_kvm () in
  let vm = create_vm fd in
  let vcpu = create_vcpu vm 0 in
  vcpu_debug_dump_sregs vcpu

(* ------------------------------------------------------------------ *)
(* run                                                                 *)
(* ------------------------------------------------------------------ *)

(* COM1 transmit/receive register; we treat every OUT to it as console
   output.  A real UART would also need LSR polling, but KVM delivers every
   port access to userspace synchronously, so ordering is preserved. *)
let com1_port = 0x3F8
let com2_port = 0x2F8

let handle_io trace =
  let port = io_port () in
  let size = io_size () in
  let count = io_count () in
  let dir = io_direction () in
  let total = size * count in
  if dir = io_dir_out then begin
    let data = run_read (io_data_offset ()) total in
    if trace then
      Printf.eprintf "[ocaml-kvm] OUT port=0x%03x size=%d count=%d data=%S\n"
        port size count (Bytes.to_string data);
    if port = com1_port || port = com2_port then begin
      for i = 0 to Bytes.length data - 1 do
        print_char (Bytes.get data i)
      done;
      flush stdout
    end
  end else begin
    (* The guest is reading from a port; we have no devices, so answer
       with zeros. *)
    if trace then
      Printf.eprintf "[ocaml-kvm] IN  port=0x%03x size=%d count=%d -> 0\n"
        port size count;
    run_write (io_data_offset ()) (Bytes.make total '\000') total
  end

let rec exec trace max_exits n vcpu =
  if n >= max_exits then begin
    Printf.eprintf "ocaml-kvm: giving up after %d exits\n" max_exits;
    exit 1
  end;
  let reason =
    try vcpu_run vcpu with
    | Unix.Unix_error (Unix.EINTR, _, _) -> Exit.Intr
  in
  if trace then
    Printf.eprintf "[ocaml-kvm] exit: %s\n" (Exit.name reason);
  match reason with
  | Exit.Hlt ->
      Printf.printf "\nocaml-kvm: guest halted (HLT) after %d exits\n" (n + 1);
      exit 0
  | Exit.Shutdown ->
      Printf.eprintf
        "ocaml-kvm: guest shutdown (triple fault?) after %d exits\n" (n + 1);
      exit 1
  | Exit.Io ->
      handle_io trace;
      exec trace max_exits (n + 1) vcpu
  | Exit.Mmio ->
      let addr = mmio_addr () in
      let len = mmio_len () in
      let w = mmio_is_write () in
      Printf.eprintf "[ocaml-kvm] MMIO %s at 0x%Lx (%d bytes) -- no device, \
                      %s\n"
        (if w then "write" else "read") addr len
        (if w then "dropping" else "returning zeros");
      if not w then mmio_set_data (Bytes.make len '\000') len;
      exec trace max_exits (n + 1) vcpu
  | Exit.Intr ->
      exec trace max_exits n vcpu (* signal interrupted KVM_RUN; just retry *)
  | Exit.Internal_error ->
      Printf.eprintf "ocaml-kvm: KVM internal error (suberror %d)\n"
        (internal_suberror ());
      exit 1
  | Exit.Fail_entry ->
      Printf.eprintf "ocaml-kvm: vCPU entry failed (reason 0x%Lx)\n"
        (fail_entry_reason ());
      exit 1
  | other ->
      Printf.eprintf "ocaml-kvm: unhandled exit reason %s\n"
        (Exit.name other);
      exit 1

let cmd_run opts =
  let image = ref None in
  let entry = ref 0x7C00 in
  let ram_mib = ref 16 in
  let trace = ref false in
  let max_exits = ref 100_000 in
  let rec parse = function
    | [] -> ()
    | "--image" :: f :: r -> image := Some f; parse r
    | "--entry" :: e :: r -> entry := int_of_string e; parse r
    | "--ram" :: n :: r -> ram_mib := int_of_string n; parse r
    | "--trace" :: r -> trace := true; parse r
    | "--max-exits" :: n :: r -> max_exits := int_of_string n; parse r
    | x :: _ -> Printf.eprintf "ocaml-kvm: unknown option %S\n" x; exit 2
  in
  parse opts;
  let image_path =
    match !image with
    | Some f -> f
    | None -> (
        match find_default_image () with
        | Some f -> f
        | None ->
            Printf.eprintf
              "ocaml-kvm: no boot image found (looked for %s); \
               pass --image FILE\n"
              (String.concat ", " default_images);
            exit 1)
  in
  let img = read_file image_path in
  Printf.eprintf "ocaml-kvm: image %s (%d bytes), entry 0x%x, RAM %d MiB\n"
    image_path (String.length img) !entry !ram_mib;
  if String.length img > !ram_mib * 1024 * 1024 then begin
    Printf.eprintf "ocaml-kvm: image does not fit in RAM\n";
    exit 1
  end;
  let fd = open_kvm () in
  let vm = create_vm fd in
  let ram_size = Int64.of_int (!ram_mib * 1024 * 1024) in
  let ram_addr = alloc_guest_mem ram_size in
  set_memslot vm ~slot:0 ~guest_phys_addr:0L ~size:ram_size ~host_addr:ram_addr;
  guest_write ram_addr 0 (Bytes.of_string img) (String.length img);
  let v = create_vcpu vm 0 in
  boot_real v (Int64.of_int !entry);
  exec !trace !max_exits 0 v

(* ------------------------------------------------------------------ *)

let () =
  match Array.to_list Sys.argv |> List.tl with
  | [] | ["help"] | ["--help"] | ["-h"] -> usage ()
  | ["check"] -> cmd_check ()
  | ["dump-sregs"] -> cmd_dump_sregs ()
  | "run" :: opts -> cmd_run opts
  | _ -> usage ()