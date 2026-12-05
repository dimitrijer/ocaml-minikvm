/*
 * kvm_stubs.c -- thin C FFI bindings for the Linux KVM API (x86).
 *
 * Design notes:
 *  - One global `struct kvm_run` buffer is allocated on the first KVM_RUN
 *    (sized via KVM_GET_VCPU_MMAP_SIZE) and reused for every run.  This is
 *    fine for the single-vCPU, single-threaded emulator this project builds.
 *  - After caml_kvm_vcpu_run() returns, the exit-specific fields are read
 *    back through the accessor stubs below (caml_kvm_run_io_*, caml_kvm_mmio_*).
 *  - Guest memory is plain anonymous mmap; KVM pins the pages itself when the
 *    memory region is registered, so no OCaml-side marshalling is needed.
 */

#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/misc.h>
#include <caml/unixsupport.h>

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <linux/kvm.h>

/* ------------------------------------------------------------------ */
/* helpers                                                             */
/* ------------------------------------------------------------------ */

static value val_int(int v) { return Val_long(v); }

static int xioctl(int fd, unsigned long request, void *arg)
{
  int r = ioctl(fd, request, arg);
  if (r < 0) {
    char buf[64];
    snprintf(buf, sizeof buf, "kvm ioctl (req 0x%lx)", request);
    uerror(buf, Nothing);
  }
  return r;
}

/* Read-only pointer to a Bytes.t argument. */
#define Bytes_ptr(v) ((const char *)String_val(v))

/* Writable pointer into a freshly allocated string. */
#define New_string_ptr(v) ((char *)String_val(v))

/* vCPU run-buffer size, learned at VM creation (KVM_GET_VCPU_MMAP_SIZE is
   a /dev/kvm ioctl, unavailable on the vcpu fd). */
static uint32_t vcpu_run_size = 0;

/* ------------------------------------------------------------------ */
/* /dev/kvm lifecycle                                                  */
/* ------------------------------------------------------------------ */

CAMLprim value caml_kvm_open(value unit)
{
  int fd = open("/dev/kvm", O_RDWR | O_CLOEXEC);
  if (fd < 0)
    uerror("open(/dev/kvm)", Nothing);
  return val_int(fd);
}

CAMLprim value caml_kvm_api_version(value fdv)
{
  return val_int(xioctl(Int_val(fdv), KVM_GET_API_VERSION, NULL));
}

CAMLprim value caml_kvm_check_extension(value fdv, value extv)
{
  return val_int(xioctl(Int_val(fdv), KVM_CHECK_EXTENSION,
                        (void *)(long)Int_val(extv)));
}

CAMLprim value caml_kvm_vcpu_mmap_size(value fdv)
{
  return val_int(xioctl(Int_val(fdv), KVM_GET_VCPU_MMAP_SIZE, NULL));
}

CAMLprim value caml_kvm_create_vm(value fdv)
{
  int fd = Int_val(fdv);
  int vmfd = xioctl(fd, KVM_CREATE_VM, 0);
  /* Remember the vcpu run-buffer size here: KVM_GET_VCPU_MMAP_SIZE is a
     /dev/kvm ioctl and cannot be issued on the vcpu fd later. */
  vcpu_run_size = (uint32_t)xioctl(fd, KVM_GET_VCPU_MMAP_SIZE, NULL);
  return val_int(vmfd);
}

CAMLprim value caml_kvm_create_vcpu(value vmfdv, value idv)
{
  return val_int(xioctl(Int_val(vmfdv), KVM_CREATE_VCPU,
                        (void *)(long)Int_val(idv)));
}

CAMLprim value caml_kvm_set_memslot(value vmfdv, value slotv,
                                    value guest_physv, value sizev,
                                    value host_addrv)
{
  struct kvm_userspace_memory_region r;
  r.slot = Int_val(slotv);
  r.flags = 0;
  r.guest_phys_addr = (uint64_t)Int64_val(guest_physv);
  r.memory_size = (uint64_t)Int64_val(sizev);
  r.userspace_addr = (uint64_t)Nativeint_val(host_addrv);
  xioctl(Int_val(vmfdv), KVM_SET_USER_MEMORY_REGION, &r);
  return Val_unit;
}

/* ------------------------------------------------------------------ */
/* guest memory                                                        */
/* ------------------------------------------------------------------ */

CAMLprim value caml_kvm_alloc_guest_mem(value sizev)
{
  uint64_t size = (uint64_t)Int64_val(sizev);
  void *p = mmap(NULL, size, PROT_READ | PROT_WRITE,
                 MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (p == MAP_FAILED)
    uerror("mmap(guest memory)", Nothing);
  return caml_copy_nativeint((intnat)p);
}

CAMLprim value caml_kvm_guest_write(value addrv, value offv, value bv, value lenv)
{
  char *base = (char *)(intnat)Nativeint_val(addrv);
  memcpy(base + Int_val(offv), Bytes_ptr(bv), (size_t)Int_val(lenv));
  return Val_unit;
}

CAMLprim value caml_kvm_guest_read(value addrv, value offv, value lenv)
{
  char *base = (char *)(intnat)Nativeint_val(addrv);
  uint64_t len = (uint64_t)Int_val(lenv);
  value res = caml_alloc_string((int)len);
  memcpy(New_string_ptr(res), base + Int_val(offv), (size_t)len);
  return res;
}

/* ------------------------------------------------------------------ */
/* vCPU run loop                                                       */
/* ------------------------------------------------------------------ */

static struct kvm_run *run_buf = NULL;
static uint32_t run_buf_size = 0;

CAMLprim value caml_kvm_vcpu_run(value fdv)
{
  int fd = Int_val(fdv);
  if (run_buf == NULL) {
    /* The run buffer must be an mmap of the vcpu fd: the kernel only knows
       about it through that mapping (vcpu->run), and writes exit info into
       it.  Single-vCPU limitation: one buffer for the whole process. */
    if (vcpu_run_size == 0)
      caml_failwith("kvm: create a VM before running a vCPU");
    void *p = mmap(NULL, vcpu_run_size, PROT_READ | PROT_WRITE, MAP_SHARED,
                   fd, 0);
    if (p == MAP_FAILED)
      uerror("mmap(vcpu run buffer)", Nothing);
    run_buf = p;
    run_buf_size = vcpu_run_size;
  }
  /* NOTE: the KVM_RUN ioctl must be issued with a zero argument on recent
     kernels (passing the run-buffer pointer yields EINVAL); the kernel
     finds the buffer through the vcpu-fd mmap above.  EINTR is retried
     here: a signal interrupting the run is normal and the ioctl is the
     right place to absorb it. */
  int r;
  do {
    r = ioctl(fd, KVM_RUN, 0);
  } while (r < 0 && errno == EINTR);
  if (r < 0) {
    char buf[64];
    snprintf(buf, sizeof buf, "kvm ioctl (req 0x%lx)", (unsigned long)KVM_RUN);
    uerror(buf, Nothing);
  }
  return val_int((int)run_buf->exit_reason);
}

/* --- KVM_EXIT_IO --- */

CAMLprim value caml_kvm_run_io_direction(value unit)
{
  return val_int(run_buf->io.direction);
}

CAMLprim value caml_kvm_run_io_size(value unit)
{
  return val_int(run_buf->io.size);
}

CAMLprim value caml_kvm_run_io_port(value unit)
{
  return val_int(run_buf->io.port);
}

CAMLprim value caml_kvm_run_io_count(value unit)
{
  return Val_long(run_buf->io.count);
}

CAMLprim value caml_kvm_run_io_data_offset(value unit)
{
  return val_int((int)run_buf->io.data_offset);
}

/* Copy `len` bytes out of the run buffer at `off`. */
CAMLprim value caml_kvm_run_read(value offv, value lenv)
{
  uint64_t off = (uint64_t)Int_val(offv);
  uint64_t len = (uint64_t)Int_val(lenv);
  if (off + len > run_buf_size)
    caml_failwith("kvm: run buffer read out of bounds");
  value res = caml_alloc_string((int)len);
  memcpy(New_string_ptr(res), (char *)run_buf + off, (size_t)len);
  return res;
}

/* Copy `len` bytes of `bv` into the run buffer at `off` (used to answer
   KVM_EXIT_IO_IN). */
CAMLprim value caml_kvm_run_write(value offv, value bv, value lenv)
{
  uint64_t off = (uint64_t)Int_val(offv);
  uint64_t len = (uint64_t)Int_val(lenv);
  if (off + len > run_buf_size)
    caml_failwith("kvm: run buffer write out of bounds");
  memcpy((char *)run_buf + off, Bytes_ptr(bv), (size_t)len);
  return Val_unit;
}

/* --- KVM_EXIT_MMIO --- */

CAMLprim value caml_kvm_mmio_addr(value unit)
{
  return caml_copy_int64((int64_t)run_buf->mmio.phys_addr);
}

CAMLprim value caml_kvm_mmio_len(value unit)
{
  return val_int(run_buf->mmio.len);
}

CAMLprim value caml_kvm_mmio_is_write(value unit)
{
  return Val_bool(run_buf->mmio.is_write);
}

CAMLprim value caml_kvm_mmio_data(value unit)
{
  int len = run_buf->mmio.len;
  if (len > 8)
    len = 8;
  value res = caml_alloc_string(len);
  memcpy(New_string_ptr(res), run_buf->mmio.data, (size_t)len);
  return res;
}

CAMLprim value caml_kvm_mmio_set_data(value bv, value lenv)
{
  int len = Int_val(lenv);
  if (len > 8)
    len = 8;
  memcpy(run_buf->mmio.data, Bytes_ptr(bv), (size_t)len);
  return Val_unit;
}

/* --- other exits --- */

CAMLprim value caml_kvm_internal_suberror(value unit)
{
  return val_int((int)run_buf->internal.suberror);
}

CAMLprim value caml_kvm_fail_entry_reason(value unit)
{
  return caml_copy_int64((int64_t)run_buf->fail_entry.hardware_entry_failure_reason);
}

/* ------------------------------------------------------------------ */
/* registers                                                           */
/* ------------------------------------------------------------------ */

CAMLprim value caml_kvm_regs_size(value unit)
{
  return val_int((int)sizeof(struct kvm_regs));
}

CAMLprim value caml_kvm_get_regs(value fdv)
{
  struct kvm_regs r;
  xioctl(Int_val(fdv), KVM_GET_REGS, &r);
  value res = caml_alloc_string((int)sizeof(r));
  memcpy(New_string_ptr(res), &r, sizeof(r));
  return res;
}

CAMLprim value caml_kvm_set_regs(value fdv, value bv)
{
  struct kvm_regs r;
  /* OCaml allocates exactly regs_size() bytes; no length check needed. */
  memcpy(&r, Bytes_ptr(bv), sizeof(r));
  xioctl(Int_val(fdv), KVM_SET_REGS, &r);
  return Val_unit;
}

CAMLprim value caml_kvm_sregs_size(value unit)
{
  return val_int((int)sizeof(struct kvm_sregs));
}

CAMLprim value caml_kvm_get_sregs(value fdv)
{
  struct kvm_sregs s;
  xioctl(Int_val(fdv), KVM_GET_SREGS, &s);
  value res = caml_alloc_string((int)sizeof(s));
  memcpy(New_string_ptr(res), &s, sizeof(s));
  return res;
}

CAMLprim value caml_kvm_set_sregs(value fdv, value bv)
{
  struct kvm_sregs s;
  /* OCaml allocates exactly sregs_size() bytes; no length check needed. */
  memcpy(&s, Bytes_ptr(bv), sizeof(s));
  xioctl(Int_val(fdv), KVM_SET_SREGS, &s);
  return Val_unit;
}

/* ------------------------------------------------------------------ */
/* real-mode boot helper                                               */
/* ------------------------------------------------------------------ */

/*
 * Put the vCPU into a state where it starts fetching instructions at the
 * physical address `entry`, with no firmware involved:
 *
 *  - every segment gets base 0, limit 0xFFFF, selector 0, so in real mode
 *    the linear address is just (selector << 4) + rip = rip;
 *  - RIP is set to `entry` (and RSP to the same place, unused by our
 *    boot code);
 *  - all other segment attributes are kept as the kernel reset state.
 */
CAMLprim value caml_kvm_boot_real(value fdv, value entryv)
{
  int fd = Int_val(fdv);
  uint64_t entry = (uint64_t)Int64_val(entryv);
  struct kvm_sregs s;
  struct kvm_regs r;
  struct kvm_segment *segs[8];
  int i;

  xioctl(fd, KVM_GET_SREGS, &s);

  segs[0] = &s.cs; segs[1] = &s.ds; segs[2] = &s.es; segs[3] = &s.fs;
  segs[4] = &s.gs; segs[5] = &s.ss; segs[6] = &s.tr; segs[7] = &s.ldt;
  for (i = 0; i < 8; i++) {
    struct kvm_segment *sg = segs[i];
    sg->base = 0;
    sg->limit = 0xFFFF;
    sg->selector = 0;
    sg->present = 1;
    sg->unusable = 0;
    sg->db = 0; /* 16-bit default operand size (real mode) */
  }

  xioctl(fd, KVM_SET_SREGS, &s);

  xioctl(fd, KVM_GET_REGS, &r);
  r.rip = entry;
  r.rsp = entry;
  r.rflags = 0x2; /* reserved bit 1, as on real hardware */
  xioctl(fd, KVM_SET_REGS, &r);

  return Val_unit;
}

/* Debug helper: dump the current segment state to stderr. */
CAMLprim value caml_kvm_debug_dump_sregs(value fdv)
{
  struct kvm_sregs s;
  struct kvm_regs r;
  const char *names[8] = { "cs", "ds", "es", "fs", "gs", "ss", "tr", "ldt" };
  struct kvm_segment *segs[8];
  int i;

  xioctl(Int_val(fdv), KVM_GET_SREGS, &s);
  xioctl(Int_val(fdv), KVM_GET_REGS, &r);

  segs[0] = &s.cs; segs[1] = &s.ds; segs[2] = &s.es; segs[3] = &s.fs;
  segs[4] = &s.gs; segs[5] = &s.ss; segs[6] = &s.tr; segs[7] = &s.ldt;
  fprintf(stderr, "[kvm-debug] rip=0x%llx rsp=0x%llx rflags=0x%llx\n",
          (unsigned long long)r.rip, (unsigned long long)r.rsp,
          (unsigned long long)r.rflags);
  for (i = 0; i < 8; i++) {
    struct kvm_segment *sg = segs[i];
    fprintf(stderr,
            "[kvm-debug] %s: base=0x%llx limit=0x%x sel=0x%04x "
            "type=%x present=%d dpl=%d db=%d s=%d l=%d g=%d unusable=%d\n",
            names[i], (unsigned long long)sg->base, sg->limit, sg->selector,
            sg->type, sg->present, sg->dpl, sg->db, sg->s, sg->l, sg->g,
            sg->unusable);
  }
  fprintf(stderr, "[kvm-debug] cr0=0x%llx cr3=0x%llx cr4=0x%llx efer=0x%llx\n",
          (unsigned long long)s.cr0, (unsigned long long)s.cr3,
          (unsigned long long)s.cr4, (unsigned long long)s.efer);
  return Val_unit;
}