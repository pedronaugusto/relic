/* musl's iconv, the one a git built with musl converts through (Alpine's, and
   preflight's held git on riscv64, built with zig cc): musl's own sources as
   the Zig that builds this tool ships them (lib/libc/musl/src), compiled for
   the host under names of their own beside Apple's libiconv, which the tool
   links too. tools/musl/ stands in for the two internal headers they ask for. */
#define iconv_open relic_musl_iconv_open
#define iconv relic_musl_iconv
#define mbrtowc relic_musl_mbrtowc
#define wcrtomb relic_musl_wcrtomb
#define wctomb relic_musl_wctomb
#include "multibyte/internal.c"
#include "multibyte/mbrtowc.c"
#include "multibyte/wcrtomb.c"
#include "multibyte/wctomb.c"
#include "locale/iconv.c"
