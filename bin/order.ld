/* The order of the command's code and read-only data (ld's --section-ordering-file: these first, the rest as the
   default script says). Every unit's initialisation, which the start-up runs, one after the other: each sits apart in
   its unit's code otherwise, and the kernel maps the code a start touches by 64 KB around each page it runs
   (fault-around). The markers of the units' starts come first, so that the code the runtime knows as OCaml's (from the
   lowest start to the highest end) still holds them all. Then the bytes of the plugins the command carries
   (plugins/carried.c), first in the read-only data, on 64 KB boundaries: the data a start reads stays in one piece
   after them, away from them. */
.text : { *(.text.caml.caml*.code_begin) *(.text.caml.caml*.entry) }
.rodata : { *(.rodata.cepheus_plugins) }
