/* The plugins the cepheus command carries (src/plugin.ml), their bytes in the program's read-only data, which no start
   touches: the EL reasoner's (cepheus_dl.cmxs), SPARQL's engine (cepheus_sparql.cmxs), full-text search's
   (cepheus_search.cmxs) and the formula language's (cepheus_formula.cmxs), built beside this file (plugins/dune;
   carried.h holds their checksums, so that a new plugin compiles this file again). A plugin's file for the runtime's
   loader is made at its first use from these bytes
   (src/plugin_stubs.c: on Linux a sealed memfd; elsewhere a file of the temporary folder, mode 0600). The program's own
   pages of the bytes, read to write the file, are given back at once (madvise(2) MADV_DONTNEED on the whole pages they
   fill: clean pages of the program's file, read again from it if ever touched), so that a plugin costs a process its
   loaded code alone, as when it came from a file. */

#define _GNU_SOURCE
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include "carried.h"

#ifdef __APPLE__
#define CARRY(sym, file)                                                                                              \
  __asm__(".const_data\n.p2align 4\n.private_extern _" sym "\n_" sym ":\n.incbin \"" file "\"\n.private_extern _" sym \
          "_end\n_" sym "_end:\n.text\n")
#else
/* on 64 KB boundaries, before and after, and first in the read-only data (bin/order.ld): the kernel maps a file's pages
   by 64 KB around each one touched (fault-around), and the data a start reads would otherwise bring some of these
   bytes in */
#define CARRY(sym, file)                                                                                              \
  __asm__(".section .rodata.cepheus_plugins,\"a\",@progbits\n.p2align 16\n.globl " sym "\n.hidden " sym "\n" sym    \
          ":\n.incbin \"" file "\"\n.globl " sym "_end\n.hidden " sym "_end\n" sym "_end:\n.p2align 16\n.previous\n")
#endif

CARRY("cepheus_dl_bytes", "cepheus_dl.cmxs");
CARRY("cepheus_sparql_bytes", "cepheus_sparql.cmxs");
CARRY("cepheus_search_bytes", "cepheus_search.cmxs");
CARRY("cepheus_formula_bytes", "cepheus_formula.cmxs");

extern const char cepheus_dl_bytes[], cepheus_dl_bytes_end[];
extern const char cepheus_sparql_bytes[], cepheus_sparql_bytes_end[];
extern const char cepheus_search_bytes[], cepheus_search_bytes_end[];
extern const char cepheus_formula_bytes[], cepheus_formula_bytes_end[];

/* the file made from n bytes: src/plugin_stubs.c */
value cepheus_plugin_file(value vname, const char *start, size_t n);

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

/* Some (path, temporary) for a plugin this program carries, None for another name: the file to load; temporary, to
   remove once loaded */
CAMLprim value cepheus_plugin_open(value vname)
{
  CAMLparam1(vname);
  CAMLlocal2(res, some);
  const char *name = String_val(vname), *start, *end;
  if (strcmp(name, "cepheus_dl") == 0) { start = cepheus_dl_bytes; end = cepheus_dl_bytes_end; }
  else if (strcmp(name, "cepheus_sparql") == 0) { start = cepheus_sparql_bytes; end = cepheus_sparql_bytes_end; }
  else if (strcmp(name, "cepheus_search") == 0) { start = cepheus_search_bytes; end = cepheus_search_bytes_end; }
  else if (strcmp(name, "cepheus_formula") == 0) { start = cepheus_formula_bytes; end = cepheus_formula_bytes_end; }
  else CAMLreturn(Val_none);
  res = cepheus_plugin_file(vname, start, (size_t)(end - start));
  give_back(start, end);
  some = caml_alloc_some(res);
  CAMLreturn(some);
}
