// A small C interface over Golden Gate's C core for the Swift app: one secure session per handle,
// a Gattlink -> IPv4/UDP -> DTLS server (PSK) -> CoAP stack fed by CoreBluetooth.
// Copyright 2026 Misek AB. GPL-3.0; see LICENSE and NOTICE.md at the repository root.
#ifndef AB_GOLDEN_GATE_H
#define AB_GOLDEN_GATE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct ABGGSession ABGGSession;

/// Kinds of events passed to ABGGEventFn.
enum {
    ABGG_EVENT_TLS = 1,   ///< a = TLS state (0 init, 1 handshake, 2 session, 3 error), b = last error
    ABGG_EVENT_STACK = 2, ///< a = Golden Gate 4CC event type, b = event data (stall time)
};

/// Golden Gate event types the app cares about.
#define ABGG_GATTLINK_SESSION_READY  0x676c732b // gls+
#define ABGG_GATTLINK_SESSION_RESENT 0x676c732d // gls-
#define ABGG_TLS_UNKNOWN_IDENTITY    (-10601)

/// The callbacks run on Golden Gate's own thread; copy what you need and hop to your queue.
/// `tag` is the value passed to ABGG_SessionCreate.
typedef void (*ABGGTxFn)(intptr_t tag, const uint8_t* data, size_t size);
typedef void (*ABGGEventFn)(intptr_t tag, int kind, int a, int b);
/// `code` is the CoAP response code (class << 5 | detail), or a negative Golden Gate error.
typedef void (*ABGGResponseFn)(intptr_t tag, int token, int code, const uint8_t* payload, size_t size);

/// Initialises Golden Gate and starts its loop thread. Safe to call more than once.
int ABGG_Init(void);

/// Builds a hub stack ("DSNG") with a DTLS server. With refuse_keys, the key resolver refuses every
/// identity, which makes the band reset its Gattlink session (the hand-off back to Google Health);
/// otherwise it resolves only BOOTSTRAP.
ABGGSession* ABGG_SessionCreate(bool refuse_keys, intptr_t tag, ABGGTxFn tx, ABGGEventFn event,
                                ABGGResponseFn response, int* result);
int  ABGG_SessionStart(ABGGSession* session);
/// Hands one packet received from the band's RX characteristic to the stack.
void ABGG_SessionReceive(ABGGSession* session, const uint8_t* data, size_t size);
/// Sends a non-blockwise CoAP request. method: 1 GET, 2 POST, 3 PUT. max_resend < 0 uses the default.
int  ABGG_SessionRequest(ABGGSession* session, int method, const char* path, const uint8_t* body,
                         size_t body_size, int max_resend, int token);
void ABGG_SessionDestroy(ABGGSession* session);

#endif
