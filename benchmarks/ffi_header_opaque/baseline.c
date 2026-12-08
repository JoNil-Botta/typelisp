/* Uses the opaque Session of ffi_header_opaque.tl only through pointers. */
#include "ffi_header_opaque.h"

int64_t ffi_header_opaque_drive(void);

int64_t ffi_header_opaque_drive(void) {
    /* Scalar stores, not `= {0}`: an aggregate initializer can lower to a
     * memset call, which the freestanding Windows link does not provide. */
    int64_t storage[2];
    storage[0] = 0;
    storage[1] = 0;
    Session *session = (Session *)(void *)storage;
    const Session *view = session;

    fo_session_init(session, 40);
    fo_session_hit(session);
    return fo_session_id(view) + fo_session_hit(session);
}
