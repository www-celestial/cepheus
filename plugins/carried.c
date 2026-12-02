/* The plugins the cepheus command carries (src/plugin.ml), their bytes in the program's read-only data, which no start
   touches: the EL reasoner's (cepheus_dl.cmxs) and SPARQL's engine (cepheus_sparql.cmxs), built beside this file
   (plugins/dune; carried.h holds their checksums, so that a new plugin compiles this file again). A plugin's file for
   the runtime's loader, made at its first use: on Linux a memfd (memfd_create(2)) sealed against any write, growth or
   shrink (fcntl(2) F_ADD_SEALS) once written, loaded as /proc/self/fd/N; elsewhere a file of mkstemp(3) under TMPDIR
   (else /tmp), mode 0600, which the caller removes once it is loaded. The program's own pages of the bytes, read to
   write the file, are given back at once (madvise(2) MADV_DONTNEED on the whole pages they fill: clean pages of the
   program's file, read again from it if ever touched), so that a plugin costs a process its loaded code alone, as
   when it came from a file. */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/unixsupport.h>
#include "carried.h"

#ifdef __APPLE__
#define CARRY(sym, file)                                                                                              \
  __asm__(".const_data\n.p2align 4\n.private_extern _" sym "\n_" sym ":\n.incbin \"" file "\"\n.private_extern _" sym \
          "_end\n_" sym "_end:\n.text\n")
#else
#define CARRY(sym, file)                                                                                              \
  __asm__(".section .rodata.cepheus_plugins,\"a\",@progbits\n.p2align 4\n.globl " sym "\n.hidden " sym "\n" sym     \
          ":\n.incbin \"" file "\"\n.globl " sym "_end\n.hidden " sym "_end\n" sym "_end:\n.previous\n")
#endif

CARRY("cepheus_dl_bytes", "cepheus_dl.cmxs");
CARRY("cepheus_sparql_bytes", "cepheus_sparql.cmxs");

extern const char cepheus_dl_bytes[], cepheus_dl_bytes_end[];
extern const char cepheus_sparql_bytes[], cepheus_sparql_bytes_end[];

static int write_all(int fd, const char *p, size_t n)
{
  while (n > 0) {
    ssize_t w = write(fd, p, n);
    if (w < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    p += w;
    n -= (size_t)w;
  }
  return 0;
}

/* the whole pages of [start, end) out of the process's resident memory: they are of the program's read-only data, a
   private mapping of its file never written, so the kernel drops them and reads them again from the file if touched */
static void give_back(const char *start, const char *end)
{
#ifdef MADV_DONTNEED
  long pg = sysconf(_SC_PAGESIZE);
  if (pg <= 0) return;
  uintptr_t a = ((uintptr_t)start + (uintptr_t)pg - 1) & ~((uintptr_t)pg - 1), b = (uintptr_t)end & ~((uintptr_t)pg - 1);
  if (b > a) (void)madvise((void *)a, b - a, MADV_DONTNEED);
#else
  (void)start;
  (void)end;
#endif
}

/* Some (path, fd, temporary) for a plugin this program carries, None for another name: the file to load; fd >= 0 to
   close once loaded; temporary, to remove once loaded */
CAMLprim value cepheus_plugin_open(value vname)
{
  CAMLparam1(vname);
  CAMLlocal3(res, path, some);
  const char *name = String_val(vname), *start, *end;
  char file[4096];
  int fd, temporary = 0;
  if (strcmp(name, "cepheus_dl") == 0) { start = cepheus_dl_bytes; end = cepheus_dl_bytes_end; }
  else if (strcmp(name, "cepheus_sparql") == 0) { start = cepheus_sparql_bytes; end = cepheus_sparql_bytes_end; }
  else CAMLreturn(Val_none);
#ifdef __linux__
  fd = memfd_create(name, MFD_CLOEXEC | MFD_ALLOW_SEALING);
  if (fd < 0) caml_uerror("memfd_create", vname);
  if (write_all(fd, start, (size_t)(end - start)) < 0
      || fcntl(fd, F_ADD_SEALS, F_SEAL_WRITE | F_SEAL_GROW | F_SEAL_SHRINK | F_SEAL_SEAL) < 0) {
    int e = errno;
    close(fd);
    errno = e;
    caml_uerror("memfd", vname);
  }
  give_back(start, end);
  snprintf(file, sizeof file, "/proc/self/fd/%d", fd);
#else
  const char *dir = getenv("TMPDIR");
  if (dir == NULL || dir[0] == '\0') dir = "/tmp";
  if (snprintf(file, sizeof file, "%s/%s-XXXXXX", dir, name) >= (int)sizeof file) caml_failwith("TMPDIR is too long");
  fd = mkstemp(file);
  if (fd < 0) caml_uerror("mkstemp", vname);
  if (write_all(fd, start, (size_t)(end - start)) < 0) {
    int e = errno;
    close(fd);
    unlink(file);
    errno = e;
    caml_uerror("write", vname);
  }
  give_back(start, end);
  temporary = 1;
#endif
  path = caml_copy_string(file);
  res = caml_alloc_tuple(3);
  Store_field(res, 0, path);
  Store_field(res, 1, Val_int(fd));
  Store_field(res, 2, Val_bool(temporary));
  some = caml_alloc_some(res);
  CAMLreturn(some);
}

CAMLprim value cepheus_plugin_close(value fd)
{
  close(Int_val(fd));
  return Val_unit;
}
