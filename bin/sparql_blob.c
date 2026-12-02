/* SPARQL's engine inside the cepheus command: the plugin's bytes (bin/dune builds cepheus-sparql.cmxs) in the program's
   read-only data, which no start touches, and a file of them for the runtime's loader on first use. On Linux, a
   sealed memfd (memfd_create(2), fcntl(2) F_ADD_SEALS: no write, no growth, no shrink once written), loaded as
   /proc/self/fd/N; elsewhere, a file of mkstemp(3) under TMPDIR (else /tmp), mode 0600, which the caller removes
   once it is loaded. */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifdef __linux__
#include <sys/mman.h>
#endif
#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/unixsupport.h>
#include "sparql_blob.h"

#ifdef __APPLE__
__asm__(".const_data\n"
        ".p2align 4\n"
        ".private_extern _cepheus_sparql_blob\n_cepheus_sparql_blob:\n"
        ".incbin \"cepheus-sparql.cmxs\"\n"
        ".private_extern _cepheus_sparql_blob_end\n_cepheus_sparql_blob_end:\n"
        ".text\n");
#else
__asm__(".section .rodata.cepheus_sparql,\"a\",@progbits\n"
        ".p2align 4\n"
        ".globl cepheus_sparql_blob\n.hidden cepheus_sparql_blob\ncepheus_sparql_blob:\n"
        ".incbin \"cepheus-sparql.cmxs\"\n"
        ".globl cepheus_sparql_blob_end\n.hidden cepheus_sparql_blob_end\ncepheus_sparql_blob_end:\n"
        ".previous\n");
#endif

extern const char cepheus_sparql_blob[];
extern const char cepheus_sparql_blob_end[];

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

/* (path, fd, temporary): the file to load; fd >= 0 to close once loaded; temporary, to remove once loaded */
CAMLprim value cepheus_sparql_plugin_open(value unit)
{
  CAMLparam1(unit);
  CAMLlocal2(res, path);
  size_t n = (size_t)(cepheus_sparql_blob_end - cepheus_sparql_blob);
  char name[4096];
  int fd, temporary = 0;
#ifdef __linux__
  fd = memfd_create("cepheus-sparql", MFD_CLOEXEC | MFD_ALLOW_SEALING);
  if (fd < 0) caml_uerror("memfd_create", Nothing);
  if (write_all(fd, cepheus_sparql_blob, n) < 0
      || fcntl(fd, F_ADD_SEALS, F_SEAL_WRITE | F_SEAL_GROW | F_SEAL_SHRINK | F_SEAL_SEAL) < 0) {
    int e = errno;
    close(fd);
    errno = e;
    caml_uerror("memfd", Nothing);
  }
  snprintf(name, sizeof name, "/proc/self/fd/%d", fd);
#else
  const char *dir = getenv("TMPDIR");
  if (dir == NULL || dir[0] == '\0') dir = "/tmp";
  if (snprintf(name, sizeof name, "%s/cepheus-sparql-XXXXXX", dir) >= (int)sizeof name) caml_failwith("TMPDIR is too long");
  fd = mkstemp(name);
  if (fd < 0) caml_uerror("mkstemp", Nothing);
  if (write_all(fd, cepheus_sparql_blob, n) < 0) {
    int e = errno;
    close(fd);
    unlink(name);
    errno = e;
    caml_uerror("write", Nothing);
  }
  temporary = 1;
#endif
  path = caml_copy_string(name);
  res = caml_alloc_tuple(3);
  Store_field(res, 0, path);
  Store_field(res, 1, Val_int(fd));
  Store_field(res, 2, Val_bool(temporary));
  CAMLreturn(res);
}

CAMLprim value cepheus_sparql_plugin_close(value fd)
{
  close(Int_val(fd));
  return Val_unit;
}
