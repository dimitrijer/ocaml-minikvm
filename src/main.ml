open! Core
open! Async
open Kvm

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
      Print.eprintf "[ocaml-kvm] OUT port=0x%03x size=%d count=%d data=%S\n"
        port size count (Bytes.to_string data);
    if port = com1_port || port = com2_port then
      Print.printf "%s" (Bytes.to_string data)
  end
  else begin
    (* The guest is reading from a port; we have no devices, so answer
       with zeros. *)
    if trace then
      Print.eprintf "[ocaml-kvm] IN  port=0x%03x size=%d count=%d -> 0\n"
        port size count;
    run_write (io_data_offset ()) (Bytes.create total) total
  end
;;

(*
 * The run loop is an Async state machine: one [KVM_RUN] per step, with the
 * exit dispatch in between.
 *
 * NOTE: [KVM_RUN] is a blocking ioctl, and our nixpkgs has no thread-pool
 * package ([futures]), so it runs inline on the Async scheduler thread.
 * That is acceptable here because this program does exactly one unit of
 * Async work; if you ever add concurrent duties (a monitor, several vCPUs,
 * a management API), offload the vCPU loop to a dedicated thread first.
 *)
let rec step ~trace ~max_exits n vcpu =
  if n >= max_exits then
    return (Error (Error.createf "ocaml-kvm: giving up after %d exits" max_exits))
  else
    let%bind reason =
      Deferred.Or_error.try_with (fun () -> return (vcpu_run vcpu))
    in
    match reason with
    | Error e -> return (Error e)
    | Ok reason ->
      if trace then Print.eprintf "[ocaml-kvm] exit: %s\n" (Exit.name reason);
      (match reason with
       | Exit.Hlt ->
         Print.printf
           "\nocaml-kvm: guest halted (HLT) after %d exits\n"
           (n + 1);
         return (Ok ())
       | Exit.Shutdown ->
         return
           (Error
              (Error.createf
                 "ocaml-kvm: guest shutdown (triple fault?) after %d exits"
                 (n + 1)))
       | Exit.Io ->
         handle_io trace;
         step ~trace ~max_exits (n + 1) vcpu
       | Exit.Mmio ->
         let addr = mmio_addr () in
         let len = mmio_len () in
         let w = mmio_is_write () in
         Print.eprintf
           "[ocaml-kvm] MMIO %s at 0x%Lx (%d bytes) -- no device, %s\n"
           (if w then "write" else "read")
           addr
           len
           (if w then "dropping" else "returning zeros");
         if not w then mmio_set_data (Bytes.create len) len;
         step ~trace ~max_exits (n + 1) vcpu
       | Exit.Internal_error ->
         return
           (Error
              (Error.createf
                 "ocaml-kvm: KVM internal error (suberror %d)"
                 (internal_suberror ())))
       | Exit.Fail_entry ->
         return
           (Error
              (Error.createf
                 "ocaml-kvm: vCPU entry failed (reason 0x%Lx)"
                 (fail_entry_reason ())))
       | other ->
         return
           (Error
              (Error.createf
                 "ocaml-kvm: unhandled exit reason %s"
                 (Exit.name other))))
;;

(* ------------------------------------------------------------------ *)
(* commands                                                            *)
(* ------------------------------------------------------------------ *)

let check_command =
  Async.Command.async_or_error
    ~summary:"Probe /dev/kvm and print capabilities"
    (let%map_open.Command () = return () in
     fun () ->
       Deferred.Or_error.try_with (fun () ->
         return
           (let fd = open_kvm () in
            Print.printf "/dev/kvm:        opened (fd %d)\n" fd;
            Print.printf "API version:     %d\n" (api_version fd);
            Print.printf "vcpu mmap size:  %d bytes\n" (vcpu_mmap_size fd);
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
              caps
              ~f:(fun (name, id) ->
                Print.printf
                  "cap %-14s (%2d): %s\n"
                  name
                  id
                  (if check_extension fd id > 0 then "yes" else "no")))))
;;

let dump_sregs_command =
  Async.Command.async_or_error
    ~summary:"Create a vCPU and dump its reset segment state"
    (let%map_open.Command () = return () in
     fun () ->
       Deferred.Or_error.try_with (fun () ->
         return
           (let fd = open_kvm () in
            let vm = create_vm fd in
            let vcpu = create_vcpu vm 0 in
            vcpu_debug_dump_sregs vcpu)))
;;

let default_images =
  [ "boot.bin"; "boot/boot.bin"; "_build/default/boot/boot.bin" ]
;;

let read_file path =
  Or_error.try_with (fun () ->
    let ic = In_channel.create path in
    let s = In_channel.input_all ic in
    In_channel.close ic;
    s)
;;

let run ~image ~entry ~ram ~trace ~max_exits =
  let entry = Option.value entry ~default:0x7C00 in
  let ram_mib = Option.value ram ~default:16 in
  let max_exits = Option.value max_exits ~default:100_000 in
  let%bind image_path =
    match image with
    | Some f -> return (Ok f)
    | None ->
      let rec find_image = function
        | [] ->
          return
            (Error
               (Error.createf
                  "ocaml-kvm: no boot image found (looked for %s); pass -image FILE"
                  (String.concat ~sep:", " default_images)))
        | p :: rest ->
          let%bind exists = Sys.file_exists p in
          (match exists with
           | `Yes -> return (Ok p)
           | _ -> find_image rest)
      in
      find_image default_images
  in
  match image_path with
  | Error e -> return (Error e)
  | Ok image_path -> (
    match read_file image_path with
    | Error e -> return (Error e)
    | Ok img ->
      Print.eprintf
        "ocaml-kvm: image %s (%d bytes), entry 0x%x, RAM %d MiB\n"
        image_path
        (String.length img)
        entry
        ram_mib;
      if String.length img > ram_mib * 1024 * 1024 then
        return (Error (Error.of_string "ocaml-kvm: image does not fit in RAM"))
      else begin
        let fd = open_kvm () in
        let vm = create_vm fd in
        let ram_size = Int64.of_int (ram_mib * 1024 * 1024) in
        let ram_addr = alloc_guest_mem ram_size in
        set_memslot
          vm
          ~slot:0
          ~guest_phys_addr:0L
          ~size:ram_size
          ~host_addr:ram_addr;
        guest_write ram_addr 0 (Bytes.of_string img) (String.length img);
        let vcpu = create_vcpu vm 0 in
        boot_real vcpu (Int64.of_int entry);
        step ~trace ~max_exits 0 vcpu
      end)
;;

let run_command =
  Async.Command.async_or_error
    ~summary:"Boot an image in real mode and drive the run loop"
    (* Flag names are given bare; Core.Command normalizes them to [-name],
       so these are invoked single-dash JS-style: -image, -trace, ... *)
    (let%map_open.Command
       image =
         flag "image" ~doc:"FILE boot image (default: search for the demo image)" (optional string)
     and entry =
         flag
           "entry"
           ~doc:"ADDR entry point, DEC or 0x... (default 31744 = 0x7c00)"
           (optional int)
     and ram = flag "ram" ~doc:"MIB of guest RAM (default 16)" (optional int)
     and trace = flag "trace" ~doc:"log every VM exit" no_arg
     and max_exits =
         flag
           "max-exits"
           ~doc:"N exits before giving up (default 100000)"
           (optional int)
     and () = return ()
    in
    (* NB: the action is [fun () -> ...] with the flags captured from the
       [let%map_open.Command] scope -- [basic_command] params must resolve
       to [unit -> action].  [run] already returns
       [unit Deferred.Or_error.t]; exceptions escaping it are caught by
       [async_or_error]'s top-level Monitor. *)
    fun () -> run ~image ~entry ~ram ~trace ~max_exits)
;;

let command =
  Command.group
    ~summary:"ocaml-kvm: minimal x86 VM monitor on Linux KVM"
    [ ("check", check_command)
    ; ("run", run_command)
    ; ("dump-sregs", dump_sregs_command)
    ]
;;

let () = Command_unix.run command