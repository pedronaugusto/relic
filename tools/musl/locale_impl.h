/* musl's internal locale_impl.h, as far as its multibyte and iconv sources ask:
   the UTF-8 locale iconv.c switches to while it converts, which is all of
   musl's multibyte conversion musl's iconv uses (MB_CUR_MAX of 4). */
#ifndef RELIC_MUSL_LOCALE_IMPL_H
#define RELIC_MUSL_LOCALE_IMPL_H
typedef void *relic_musl_locale_t;
static relic_musl_locale_t relic_musl_current_locale;
#define locale_t relic_musl_locale_t
#define CURRENT_LOCALE relic_musl_current_locale
#define UTF8_LOCALE ((relic_musl_locale_t)0)
#undef MB_CUR_MAX
#define MB_CUR_MAX 4
#endif
