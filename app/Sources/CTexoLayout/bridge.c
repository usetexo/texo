#include "texo_layout.h"
#include "kernel_build.h"

/* Make the external archive a real SwiftPM input, including incremental relinks. */
const char *texo_layout_link_fingerprint(void) { return TEXO_LAYOUT_ARCHIVE_SHA256; }
