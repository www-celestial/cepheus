/* The plugins the cepheus command carries (src/plugin.ml), their bytes in the program's read-only data, which no start
   touches: full-text search's engine (cepheus_search.cmxs), built beside this file (plugins/dune; carried.h holds the
   checksums, so that a new plugin compiles this file again). A plugin's file for the runtime's loader is made at its
   first use from these bytes (src/plugin_stubs.c: a sealed memfd on Linux). */

#define _GNU_SOURCE
#include <string.h>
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

CARRY("cepheus_search_bytes", "cepheus_search.cmxs");

extern const char cepheus_search_bytes[], cepheus_search_bytes_end[];

/* the file made from n bytes: src/plugin_stubs.c */
value cepheus_plugin_file(value vname, const char *start, size_t n);

/* Some (path, fd, temporary) for a plugin this program carries, None for another name: the file to load; fd >= 0 to
   close once loaded; temporary, to remove once loaded */
CAMLprim value cepheus_plugin_open(value vname)
{
  CAMLparam1(vname);
  CAMLlocal2(res, some);
  const char *name = String_val(vname);
  if (strcmp(name, "cepheus_search") == 0)
    res = cepheus_plugin_file(vname, cepheus_search_bytes, (size_t)(cepheus_search_bytes_end - cepheus_search_bytes));
  else CAMLreturn(Val_none);
  some = caml_alloc_some(res);
  CAMLreturn(some);
}
