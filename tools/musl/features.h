/* musl's internal <features.h>, as far as its multibyte and iconv sources ask:
   tools/musl_iconv.c compiles them into the encodings tool on the host. */
#ifndef RELIC_MUSL_FEATURES_H
#define RELIC_MUSL_FEATURES_H
#define hidden __attribute__((__visibility__("hidden")))
#endif
