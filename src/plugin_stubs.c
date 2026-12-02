/* A plugin's file for the runtime's loader (src/plugin.ml), made from its bytes at its first use: on Linux a memfd
   (memfd_create(2)) sealed against any write, growth or shrink (fcntl(2) F_ADD_SEALS) once written, loaded as
   /proc/self/fd/N, the descriptor kept open as long as the process lives: the runtime's loader (dlopen(3)) knows a
   library by the name it was opened by, so a later plugin's memfd given the same number, once this one closed, would
   be taken for this plugin, already loaded; elsewhere a file of mkstemp(3) under TMPDIR (else /tmp), mode 0600, its
   name its own, which the caller removes once it is loaded. The bytes come from the program's read-only data (plugins/carried.c) or from a file whose digest the
   library that loads it carries (Plugin.beside: Cesia's engine).

   And the library this code is in, when it is not the program (Cesia's engine, which Cesia loads RTLD_LOCAL): its
   file (dladdr(3)), its symbols made visible to the plugins it loads after (dlopen(3) RTLD_NOLOAD | RTLD_GLOBAL, which
   loads nothing: it finds the library already there by its name, or fails). */

#define _GNU_SOURCE
#define CAML_NAME_SPACE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifdef __linux__
#include <sys/mman.h>
#endif
#ifndef _WIN32
#include <dlfcn.h>
#endif
#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/unixsupport.h>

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

/* (path, temporary) of the file made from the n bytes at start: temporary, to remove once loaded. Allocates nothing before the bytes are written, so that start may be an OCaml string's. */
value cepheus_plugin_file(value vname, const char *start, size_t n)
{
  CAMLparam1(vname);
  CAMLlocal2(res, path);
  const char *name = String_val(vname);
  char file[4096];
  int fd, temporary = 0;
#ifdef __linux__
  fd = memfd_create(name, MFD_CLOEXEC | MFD_ALLOW_SEALING);
  if (fd < 0) caml_uerror("memfd_create", vname);
  if (write_all(fd, start, n) < 0
      || fcntl(fd, F_ADD_SEALS, F_SEAL_WRITE | F_SEAL_GROW | F_SEAL_SHRINK | F_SEAL_SEAL) < 0) {
    int e = errno;
    close(fd);
    errno = e;
    caml_uerror("memfd", vname);
  }
  snprintf(file, sizeof file, "/proc/self/fd/%d", fd);
#else
  const char *dir = getenv("TMPDIR");
  if (dir == NULL || dir[0] == '\0') dir = "/tmp";
  if (snprintf(file, sizeof file, "%s/%s-XXXXXX", dir, name) >= (int)sizeof file) caml_failwith("TMPDIR is too long");
  fd = mkstemp(file);
  if (fd < 0) caml_uerror("mkstemp", vname);
  if (write_all(fd, start, n) < 0) {
    int e = errno;
    close(fd);
    unlink(file);
    errno = e;
    caml_uerror("write", vname);
  }
  close(fd);
  temporary = 1;
#endif
  path = caml_copy_string(file);
  res = caml_alloc_tuple(2);
  Store_field(res, 0, path);
  Store_field(res, 1, Val_bool(temporary));
  CAMLreturn(res);
}

/* the file made from an OCaml string's bytes (no allocation, so no collection, while they are written) */
CAMLprim value cepheus_plugin_of_string(value vname, value vbytes)
{
  return cepheus_plugin_file(vname, String_val(vbytes), caml_string_length(vbytes));
}

/* Some file of the library this function is in, made global (its symbols bind the plugins loaded after), when it is
   a library loaded by its name; None in the program itself (its main map has no name), or where there is no dlfcn */
CAMLprim value cepheus_plugin_self(value unit)
{
  CAMLparam1(unit);
  CAMLlocal1(path);
#ifndef _WIN32
  Dl_info info;
  void *h;
  if (dladdr((void *)&cepheus_plugin_self, &info) == 0 || info.dli_fname == NULL || info.dli_fname[0] == '\0')
    CAMLreturn(Val_none);
  h = dlopen(info.dli_fname, RTLD_NOW | RTLD_NOLOAD | RTLD_GLOBAL);
  if (h == NULL) CAMLreturn(Val_none);
  path = caml_copy_string(info.dli_fname);
  CAMLreturn(caml_alloc_some(path));
#else
  CAMLreturn(Val_none);
#endif
}
