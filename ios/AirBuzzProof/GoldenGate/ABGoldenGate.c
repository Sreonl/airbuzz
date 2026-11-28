// A small C interface over Golden Gate's C core for the Swift app. See ABGoldenGate.h.
// Built on Golden Gate (Fitbit, Apache-2.0); the stack parameters match those of Golden Gate's
// Android bindings, which AirBuzz's Android app uses. See THIRD_PARTY_NOTICES.md.
// Copyright 2026 Misek AB. GPL-3.0; see LICENSE and NOTICE.md at the repository root.
#include "ABGoldenGate.h"

#include <pthread.h>
#include <string.h>

#include "xp/coap/gg_coap.h"
#include "xp/common/gg_buffer.h"
#include "xp/common/gg_events.h"
#include "xp/common/gg_io.h"
#include "xp/common/gg_memory.h"
#include "xp/common/gg_results.h"
#include "xp/common/gg_types.h"
#include "xp/common/gg_utils.h"
#include "xp/loop/gg_loop.h"
#include "xp/module/gg_module.h"
#include "xp/stack_builder/gg_stack_builder.h"
#include "xp/stack_builder/gg_stack_builder_base.h"
#include "xp/tls/gg_tls.h"

/*----------------------------------------------------------------------
|   loop
+---------------------------------------------------------------------*/
static GG_Loop*        g_loop;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

static void* LoopThread(void* arg) {
    GG_Loop_Run((GG_Loop*)arg);
    return NULL;
}

int ABGG_Init(void) {
    pthread_mutex_lock(&g_lock);
    int result = GG_SUCCESS;
    if (!g_loop) {
        result = GG_Module_Initialize();
        GG_Loop* loop = NULL;
        if (GG_SUCCEEDED(result)) result = GG_Loop_Create(&loop);
        pthread_t thread;
        if (GG_SUCCEEDED(result)) {
            if (pthread_create(&thread, NULL, LoopThread, loop) != 0) {
                result = GG_FAILURE;
            } else {
                pthread_detach(thread);
                g_loop = loop;
            }
        }
    }
    pthread_mutex_unlock(&g_lock);
    return result;
}

/*----------------------------------------------------------------------
|   session types
+---------------------------------------------------------------------*/
typedef struct Request Request;

struct ABGGSession {
    GG_IMPLEMENTS(GG_DataSink);         // bottom of the stack writes here: packets for the band
    GG_IMPLEMENTS(GG_DataSource);       // packets from the band are fed into the stack from here
    GG_IMPLEMENTS(GG_DataSinkListener);
    GG_IMPLEMENTS(GG_TlsKeyResolver);
    GG_IMPLEMENTS(GG_EventListener);

    bool             refuse_keys;
    intptr_t         tag;
    ABGGTxFn         tx;
    ABGGEventFn      event;
    ABGGResponseFn   response;
    GG_DataSink*     stack_bottom;      // set by the stack through SetDataSink
    GG_Stack*        stack;
    GG_CoapEndpoint* endpoint;
    GG_DataSource*   top_source;
    Request*         requests;
};

struct Request {
    GG_IMPLEMENTS(GG_CoapResponseListener);
    ABGGSession*         session;
    int                  token;
    GG_CoapRequestHandle handle;
    Request*             next;
};

static const uint8_t BOOTSTRAP_IDENTITY[9] = {'B', 'O', 'O', 'T', 'S', 'T', 'R', 'A', 'P'};
static const uint8_t BOOTSTRAP_KEY[16] = {
    0x81, 0x06, 0x54, 0xe3, 0x36, 0xad, 0xca, 0xb0, 0xa0, 0x3c, 0x60, 0xf7, 0x4a, 0xa0, 0xb6, 0xfb
};

/*----------------------------------------------------------------------
|   transport: bottom of the stack
+---------------------------------------------------------------------*/
static GG_Result Tx_PutData(GG_DataSink* _self, GG_Buffer* data, const GG_BufferMetadata* metadata) {
    GG_COMPILER_UNUSED(metadata);
    ABGGSession* self = GG_SELF(ABGGSession, GG_DataSink);
    if (self->tx) self->tx(self->tag, GG_Buffer_GetData(data), GG_Buffer_GetDataSize(data));
    return GG_SUCCESS;
}

static GG_Result Tx_SetListener(GG_DataSink* _self, GG_DataSinkListener* listener) {
    GG_COMPILER_UNUSED(_self);
    GG_COMPILER_UNUSED(listener);
    return GG_SUCCESS;
}

GG_IMPLEMENT_INTERFACE(ABGGSession, GG_DataSink) {
    Tx_PutData,
    Tx_SetListener
};

static GG_Result Rx_SetDataSink(GG_DataSource* _self, GG_DataSink* sink) {
    ABGGSession* self = GG_SELF(ABGGSession, GG_DataSource);
    if (self->stack_bottom) GG_DataSink_SetListener(self->stack_bottom, NULL);
    self->stack_bottom = sink;
    if (sink) GG_DataSink_SetListener(sink, GG_CAST(self, GG_DataSinkListener));
    return GG_SUCCESS;
}

GG_IMPLEMENT_INTERFACE(ABGGSession, GG_DataSource) {
    Rx_SetDataSink
};

static void Rx_OnCanPut(GG_DataSinkListener* _self) {
    GG_COMPILER_UNUSED(_self);
}

GG_IMPLEMENT_INTERFACE(ABGGSession, GG_DataSinkListener) {
    Rx_OnCanPut
};

/*----------------------------------------------------------------------
|   keys and events
+---------------------------------------------------------------------*/
static GG_Result Keys_Resolve(GG_TlsKeyResolver* _self, const uint8_t* identity, size_t identity_size,
                              uint8_t* key, size_t* key_size) {
    ABGGSession* self = GG_SELF(ABGGSession, GG_TlsKeyResolver);
    if (self->refuse_keys) return GG_ERROR_NO_SUCH_ITEM;
    if (identity_size != sizeof(BOOTSTRAP_IDENTITY) || memcmp(identity, BOOTSTRAP_IDENTITY, identity_size)) {
        return GG_ERROR_NO_SUCH_ITEM;
    }
    if (*key_size < sizeof(BOOTSTRAP_KEY)) {
        *key_size = sizeof(BOOTSTRAP_KEY);
        return GG_ERROR_NOT_ENOUGH_SPACE;
    }
    memcpy(key, BOOTSTRAP_KEY, sizeof(BOOTSTRAP_KEY));
    *key_size = sizeof(BOOTSTRAP_KEY);
    return GG_SUCCESS;
}

GG_IMPLEMENT_INTERFACE(ABGGSession, GG_TlsKeyResolver) {
    Keys_Resolve
};

static void Events_OnEvent(GG_EventListener* _self, const GG_Event* event) {
    ABGGSession* self = GG_SELF(ABGGSession, GG_EventListener);
    if (event->type != GG_EVENT_TYPE_STACK_EVENT_FORWARD || !self->event) return;
    const GG_Event* forwarded = ((const GG_StackForwardEvent*)event)->forwarded;
    if (forwarded->type == GG_EVENT_TYPE_TLS_STATE_CHANGE) {
        GG_DtlsProtocolStatus status;
        GG_DtlsProtocol_GetStatus((GG_DtlsProtocol*)forwarded->source, &status);
        self->event(self->tag, ABGG_EVENT_TLS, (int)status.state, (int)status.last_error);
    } else {
        int data = 0;
        if (forwarded->type == GG_EVENT_TYPE_GATTLINK_SESSION_STALLED) {
            data = (int)((const GG_GattlinkStalledEvent*)forwarded)->stalled_time;
        }
        self->event(self->tag, ABGG_EVENT_STACK, (int)forwarded->type, data);
    }
}

GG_IMPLEMENT_INTERFACE(ABGGSession, GG_EventListener) {
    Events_OnEvent
};

/*----------------------------------------------------------------------
|   CoAP responses
+---------------------------------------------------------------------*/
static void Request_Remove(Request* request) {
    Request** link = &request->session->requests;
    while (*link && *link != request) link = &(*link)->next;
    if (*link) *link = request->next;
    GG_FreeMemory(request);
}

static void Request_OnAck(GG_CoapResponseListener* _self) {
    GG_COMPILER_UNUSED(_self);
}

static void Request_OnError(GG_CoapResponseListener* _self, GG_Result error, const char* message) {
    GG_COMPILER_UNUSED(message);
    Request* self = GG_SELF(Request, GG_CoapResponseListener);
    ABGGSession* session = self->session;
    if (session->response) session->response(session->tag, self->token, error < 0 ? error : -1, NULL, 0);
    Request_Remove(self);
}

static void Request_OnResponse(GG_CoapResponseListener* _self, GG_CoapMessage* message) {
    Request* self = GG_SELF(Request, GG_CoapResponseListener);
    ABGGSession* session = self->session;
    if (session->response) {
        session->response(session->tag, self->token, (int)GG_CoapMessage_GetCode(message),
                          GG_CoapMessage_GetPayload(message), GG_CoapMessage_GetPayloadSize(message));
    }
    Request_Remove(self);
}

GG_IMPLEMENT_INTERFACE(Request, GG_CoapResponseListener) {
    Request_OnAck,
    Request_OnError,
    Request_OnResponse
};

/*----------------------------------------------------------------------
|   building and destroying (on the loop thread)
+---------------------------------------------------------------------*/
static int Build(void* arg) {
    ABGGSession* self = (ABGGSession*)arg;

    // Same parameters as Golden Gate's Android bindings: Gattlink with the default probe, DTLS server.
    static const uint16_t cipher_suites[3] = {
        GG_TLS_PSK_WITH_AES_128_CCM,
        GG_TLS_PSK_WITH_AES_128_GCM_SHA256,
        GG_TLS_ECDHE_PSK_WITH_AES_128_CBC_SHA256
    };
    GG_GattlinkProbeConfig probe = {.window_size_ms = 1000, .buffer_sample_count = 50, .buffer_threshold = 400};
    GG_StackElementGattlinkParameters gattlink = {
        .rx_window = 0,
        .tx_window = 0,
        .buffer_size = 0,
        .initial_max_fragment_size = GG_STACK_BUILDER_DEFAULT_GATTLINK_FRAGMENT_SIZE,
        .probe_config = &probe
    };
    GG_TlsServerOptions server = {
        .base = {.cipher_suites = cipher_suites, .cipher_suites_count = GG_ARRAY_SIZE(cipher_suites)},
        .key_resolver = GG_CAST(self, GG_TlsKeyResolver)
    };
    GG_StackBuilderParameters parameters[2] = {
        {.element_type = GG_STACK_ELEMENT_TYPE_GATTLINK, .element_parameters = &gattlink},
        {.element_type = GG_STACK_ELEMENT_TYPE_DTLS_SERVER, .element_parameters = &server}
    };
    GG_Result result = GG_StackBuilder_BuildStack(GG_STACK_DESCRIPTOR_DTLS_SOCKET_NETIF_GATTLINK, parameters, 2,
                                                  GG_STACK_ROLE_HUB, NULL, g_loop,
                                                  GG_CAST(self, GG_DataSource), GG_CAST(self, GG_DataSink),
                                                  &self->stack);
    if (GG_FAILED(result)) return result;
    GG_EventEmitter_SetListener(GG_Stack_AsEventEmitter(self->stack), GG_CAST(self, GG_EventListener));

    result = GG_CoapEndpoint_Create(GG_Loop_GetTimerScheduler(g_loop), NULL, NULL, &self->endpoint);
    if (GG_FAILED(result)) return result;
    GG_StackElementInfo top;
    GG_StackElementPortInfo port;
    GG_Stack_GetElementByIndex(self->stack, 0, &top);
    GG_Stack_GetPortById(self->stack, top.id, GG_STACK_PORT_ID_TOP, &port);
    self->top_source = port.source;
    GG_DataSource_SetDataSink(GG_CoapEndpoint_AsDataSource(self->endpoint), port.sink);
    GG_DataSource_SetDataSink(port.source, GG_CoapEndpoint_AsDataSink(self->endpoint));
    return GG_SUCCESS;
}

static int Destroy(void* arg) {
    ABGGSession* self = (ABGGSession*)arg;
    while (self->requests) {
        Request* request = self->requests;
        if (self->endpoint) GG_CoapEndpoint_CancelRequest(self->endpoint, request->handle);
        self->requests = request->next;
        GG_FreeMemory(request);
    }
    if (self->endpoint) {
        GG_DataSource_SetDataSink(GG_CoapEndpoint_AsDataSource(self->endpoint), NULL);
        if (self->top_source) GG_DataSource_SetDataSink(self->top_source, NULL);
        GG_CoapEndpoint_Destroy(self->endpoint);
        self->endpoint = NULL;
    }
    if (self->stack) {
        // Detach the stack's bottom from our source first, as Golden Gate's Android bindings do.
        Rx_SetDataSink(GG_CAST(self, GG_DataSource), NULL);
        GG_EventEmitter_SetListener(GG_Stack_AsEventEmitter(self->stack), NULL);
        GG_Stack_Destroy(self->stack);
        self->stack = NULL;
    }
    return GG_SUCCESS;
}

ABGGSession* ABGG_SessionCreate(bool refuse_keys, intptr_t tag, ABGGTxFn tx, ABGGEventFn event,
                                ABGGResponseFn response, int* result) {
    int init = ABGG_Init();
    if (GG_FAILED(init)) {
        if (result) *result = init;
        return NULL;
    }
    ABGGSession* self = (ABGGSession*)GG_AllocateZeroMemory(sizeof(ABGGSession));
    if (!self) {
        if (result) *result = GG_ERROR_OUT_OF_MEMORY;
        return NULL;
    }
    GG_SET_INTERFACE(self, ABGGSession, GG_DataSink);
    GG_SET_INTERFACE(self, ABGGSession, GG_DataSource);
    GG_SET_INTERFACE(self, ABGGSession, GG_DataSinkListener);
    GG_SET_INTERFACE(self, ABGGSession, GG_TlsKeyResolver);
    GG_SET_INTERFACE(self, ABGGSession, GG_EventListener);
    self->refuse_keys = refuse_keys;
    self->tag = tag;
    self->tx = tx;
    self->event = event;
    self->response = response;

    int built = GG_FAILURE;
    GG_Result invoked = GG_Loop_InvokeSync(g_loop, Build, self, &built);
    if (GG_FAILED(invoked) || GG_FAILED(built)) {
        int ignored;
        GG_Loop_InvokeSync(g_loop, Destroy, self, &ignored);
        GG_FreeMemory(self);
        if (result) *result = GG_FAILED(invoked) ? invoked : built;
        return NULL;
    }
    if (result) *result = GG_SUCCESS;
    return self;
}

static int Start(void* arg) {
    return GG_Stack_Start(((ABGGSession*)arg)->stack);
}

int ABGG_SessionStart(ABGGSession* session) {
    int result = GG_FAILURE;
    GG_Result invoked = GG_Loop_InvokeSync(g_loop, Start, session, &result);
    return GG_FAILED(invoked) ? invoked : result;
}

typedef struct {
    ABGGSession*   session;
    const uint8_t* data;
    size_t         size;
} ReceiveArgs;

static int Receive(void* arg) {
    ReceiveArgs* args = (ReceiveArgs*)arg;
    if (!args->session->stack_bottom) return GG_ERROR_INVALID_STATE;
    GG_DynamicBuffer* buffer = NULL;
    GG_Result result = GG_DynamicBuffer_Create(args->size, &buffer);
    if (GG_FAILED(result)) return result;
    GG_DynamicBuffer_SetData(buffer, args->data, args->size);
    result = GG_DataSink_PutData(args->session->stack_bottom, GG_DynamicBuffer_AsBuffer(buffer), NULL);
    GG_DynamicBuffer_Release(buffer);
    return result;
}

void ABGG_SessionReceive(ABGGSession* session, const uint8_t* data, size_t size) {
    ReceiveArgs args = {session, data, size};
    int result;
    GG_Loop_InvokeSync(g_loop, Receive, &args, &result);
}

typedef struct {
    ABGGSession*   session;
    GG_CoapMethod  method;
    const char*    path;
    const uint8_t* body;
    size_t         body_size;
    int            max_resend;
    int            token;
} RequestArgs;

static int SendRequest(void* arg) {
    RequestArgs* args = (RequestArgs*)arg;
    ABGGSession* session = args->session;
    if (!session->endpoint) return GG_ERROR_INVALID_STATE;

    GG_CoapMessageOptionParam options[8];
    size_t options_count = GG_ARRAY_SIZE(options);
    GG_Result result = GG_Coap_SplitPathOrQuery(args->path, '/', options, &options_count,
                                                GG_COAP_MESSAGE_OPTION_URI_PATH);
    if (GG_FAILED(result)) return result;

    Request* request = (Request*)GG_AllocateZeroMemory(sizeof(Request));
    if (!request) return GG_ERROR_OUT_OF_MEMORY;
    GG_SET_INTERFACE(request, Request, GG_CoapResponseListener);
    request->session = session;
    request->token = args->token;

    GG_CoapClientParameters client = {
        .ack_timeout = 0,
        .max_resend_count = args->max_resend < 0 ? GG_COAP_DEFAULT_MAX_RETRANSMIT : (size_t)args->max_resend
    };
    result = GG_CoapEndpoint_SendRequest(session->endpoint, args->method, options, options_count, args->body,
                                         args->body_size, &client, GG_CAST(request, GG_CoapResponseListener),
                                         &request->handle);
    if (GG_FAILED(result)) {
        GG_FreeMemory(request);
        return result;
    }
    request->next = session->requests;
    session->requests = request;
    return GG_SUCCESS;
}

int ABGG_SessionRequest(ABGGSession* session, int method, const char* path, const uint8_t* body,
                        size_t body_size, int max_resend, int token) {
    RequestArgs args = {session, (GG_CoapMethod)method, path, body, body_size, max_resend, token};
    int result = GG_FAILURE;
    GG_Result invoked = GG_Loop_InvokeSync(g_loop, SendRequest, &args, &result);
    return GG_FAILED(invoked) ? invoked : result;
}

void ABGG_SessionDestroy(ABGGSession* session) {
    if (!session) return;
    int result;
    GG_Loop_InvokeSync(g_loop, Destroy, session, &result);
    GG_FreeMemory(session);
}
