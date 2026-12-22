#include <libraw/libraw.h>

// Swift doesn't import C arrays this long.

/// `dng_fcblack` of an unpacked file: black level per channel [0-3], pattern size [4-5], pattern [6...].
static inline const float *latent_dng_black_levels(const libraw_data_t *lr) {
    return lr->rawdata.color.dng_levels.dng_fcblack;
}

/// Tells `libraw_dcraw_process` that the raw values have no black level.
static inline void latent_clear_black_level(libraw_data_t *lr) {
    lr->rawdata.color.black = 0;
    memset(lr->rawdata.color.cblack, 0, sizeof lr->rawdata.color.cblack);
}
