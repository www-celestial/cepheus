/* Free memory given back to the system: malloc_trim(0) (glibc) releases the free pages of every malloc arena, where
   the OCaml runtime's large blocks (over 128 words) come from and go back to when the collector frees them; with
   several domains the arenas keep those pages resident long after (a load of 2 million passages: 400 MB more resident
   than the heap at its top). Nothing elsewhere (another libc). Called after a full collection (Sbuild.tidy). */

#define CAML_NAME_SPACE
#include <caml/mlvalues.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif

value cepheus_malloc_trim(value unit) {
  (void)unit;
#ifdef __GLIBC__
  malloc_trim(0);
#endif
  return Val_unit;
}
