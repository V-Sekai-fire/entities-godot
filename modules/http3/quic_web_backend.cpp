/**************************************************************************/
/*  quic_web_backend.cpp                                                  */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#ifdef GODOT_QUIC_WEB_BACKEND

#include "web_transport_peer.h"

// Browser WebTransport JS glue (quic_web_glue.js).
extern "C" {
extern int godot_wt_connect(const char *url, int url_len, const char *hashes, int hashes_len);
extern int godot_wt_is_connected(int id);
extern int godot_wt_is_closed(int id);
extern int godot_wt_send_datagram(int id, const uint8_t *data, int len);
extern int godot_wt_datagram_count(int id);
extern int godot_wt_next_datagram_size(int id);
extern int godot_wt_recv_datagram(int id, uint8_t *buf, int buf_max);
extern int godot_wt_stream_open(int id);
extern int godot_wt_stream_write(int id, int stream_id, const uint8_t *data, int len);
extern int godot_wt_stream_finish(int id, int stream_id);
extern int godot_wt_stream_available(int id, int stream_id);
extern int godot_wt_stream_read(int id, int stream_id, uint8_t *buf, int buf_max);
extern int godot_wt_stream_is_finished(int id, int stream_id);
extern void godot_wt_stream_close(int id, int stream_id);
extern void godot_wt_close(int id);
}

namespace {

struct WebSessionContext {
	int js_id = 0;
	WebTransportPeer *peer = nullptr;
	int session_state = WebTransportPeer::SESSION_DISCONNECTED;
};

WebSessionContext *_as_context(void *p_context) {
	return static_cast<WebSessionContext *>(p_context);
}

void *_connect_web_session(WebTransportPeer *p_peer, const String &p_url, const String &p_certificate_hashes) {
	CharString url_utf8 = p_url.utf8();
	CharString hashes_utf8 = p_certificate_hashes.utf8();
	int js_id = godot_wt_connect(url_utf8.get_data(), url_utf8.length(), hashes_utf8.get_data(), hashes_utf8.length());
	if (js_id <= 0) {
		return nullptr;
	}
	WebSessionContext *context = memnew(WebSessionContext);
	context->js_id = js_id;
	context->peer = p_peer;
	context->session_state = WebTransportPeer::SESSION_QUIC_HANDSHAKING;
	return context;
}

void *_create_web_session(WebTransportPeer *p_peer, const char *p_host, int p_port, const char *p_path) {
	String url = vformat("https://%s:%d%s", String::utf8(p_host), p_port, String::utf8(p_path));
	return _connect_web_session(p_peer, url, String());
}

void _destroy_web_session(void *p_context) {
	if (!p_context) {
		return;
	}
	WebSessionContext *context = _as_context(p_context);
	if (context->js_id > 0) {
		godot_wt_close(context->js_id);
	}
	memdelete(context);
}

int _web_session_state(void *p_context) {
	if (!p_context) {
		return WebTransportPeer::SESSION_DISCONNECTED;
	}
	WebSessionContext *context = _as_context(p_context);
	switch (context->session_state) {
		case WebTransportPeer::SESSION_QUIC_HANDSHAKING:
		case WebTransportPeer::SESSION_H3_SETTINGS:
		case WebTransportPeer::SESSION_WT_CONNECTING:
			if (godot_wt_is_connected(context->js_id)) {
				context->session_state = WebTransportPeer::SESSION_OPEN;
			} else if (godot_wt_is_closed(context->js_id)) {
				context->session_state = WebTransportPeer::SESSION_CLOSED;
			}
			break;
		case WebTransportPeer::SESSION_OPEN:
			if (godot_wt_is_closed(context->js_id)) {
				context->session_state = WebTransportPeer::SESSION_CLOSED;
			}
			break;
		default:
			break;
	}
	return context->session_state;
}

void _set_web_session_state(void *p_context, int p_state) {
	if (p_context) {
		_as_context(p_context)->session_state = p_state;
	}
}

Error _send_web_datagram(void *p_context, const uint8_t *p_bytes, size_t p_length) {
	if (!p_context) {
		return ERR_UNCONFIGURED;
	}
	WebSessionContext *context = _as_context(p_context);
	if (context->session_state != WebTransportPeer::SESSION_OPEN) {
		return ERR_UNCONFIGURED;
	}
	return godot_wt_send_datagram(context->js_id, p_bytes, (int)p_length) == 0 ? OK : ERR_CONNECTION_ERROR;
}

// MultiplayerPeer's reliable mode: one stream per packet, finished at once.
Error _send_web_stream(void *p_context, const uint8_t *p_bytes, size_t p_length) {
	if (!p_context) {
		return ERR_UNCONFIGURED;
	}
	WebSessionContext *context = _as_context(p_context);
	int stream_id = godot_wt_stream_open(context->js_id);
	if (stream_id <= 0) {
		return ERR_CANT_CREATE;
	}
	if (godot_wt_stream_write(context->js_id, stream_id, p_bytes, (int)p_length) != 0 ||
			godot_wt_stream_finish(context->js_id, stream_id) != 0) {
		godot_wt_stream_close(context->js_id, stream_id);
		return ERR_CONNECTION_ERROR;
	}
	return OK;
}

int _web_datagram_count(void *p_context) {
	return godot_wt_datagram_count(_as_context(p_context)->js_id);
}

PackedByteArray _web_get_datagram(void *p_context) {
	WebSessionContext *context = _as_context(p_context);
	PackedByteArray datagram;
	int size = godot_wt_next_datagram_size(context->js_id);
	if (size < 0) {
		return datagram;
	}
	datagram.resize(size);
	godot_wt_recv_datagram(context->js_id, datagram.ptrw(), size);
	return datagram;
}

int _web_open_bidirectional_stream(void *p_context) {
	int stream_id = godot_wt_stream_open(_as_context(p_context)->js_id);
	return stream_id > 0 ? stream_id : -1;
}

Error _web_stream_write(void *p_context, int p_stream_id, const uint8_t *p_bytes, int p_length) {
	return godot_wt_stream_write(_as_context(p_context)->js_id, p_stream_id, p_bytes, p_length) == 0 ? OK : ERR_CONNECTION_ERROR;
}

Error _web_stream_finish(void *p_context, int p_stream_id) {
	return godot_wt_stream_finish(_as_context(p_context)->js_id, p_stream_id) == 0 ? OK : ERR_CONNECTION_ERROR;
}

int _web_stream_available(void *p_context, int p_stream_id) {
	return godot_wt_stream_available(_as_context(p_context)->js_id, p_stream_id);
}

PackedByteArray _web_stream_read(void *p_context, int p_stream_id) {
	WebSessionContext *context = _as_context(p_context);
	PackedByteArray bytes;
	int available = godot_wt_stream_available(context->js_id, p_stream_id);
	if (available <= 0) {
		return bytes;
	}
	bytes.resize(available);
	int read = godot_wt_stream_read(context->js_id, p_stream_id, bytes.ptrw(), available);
	bytes.resize(read);
	return bytes;
}

bool _web_stream_is_finished(void *p_context, int p_stream_id) {
	return godot_wt_stream_is_finished(_as_context(p_context)->js_id, p_stream_id) != 0;
}

void _web_stream_close(void *p_context, int p_stream_id) {
	godot_wt_stream_close(_as_context(p_context)->js_id, p_stream_id);
}

} // namespace

void register_quic_picoquic_backend() {
	// Web backend: browser-native WebTransport via JS glue.
	// No picoquic, no TLS init — the browser handles everything.
	WebTransportPeer::create_session_backend_func = &_create_web_session;
	WebTransportPeer::destroy_session_backend_func = &_destroy_web_session;
	WebTransportPeer::session_state_func = &_web_session_state;
	WebTransportPeer::set_session_state_func = &_set_web_session_state;
	WebTransportPeer::send_wt_datagram_func = &_send_web_datagram;
	WebTransportPeer::send_wt_stream_func = &_send_web_stream;

	WebTransportPeer::ClientStreamBackend &backend = WebTransportPeer::client_stream_backend;
	backend.connect_to_url = &_connect_web_session;
	backend.get_available_datagram_count = &_web_datagram_count;
	backend.get_datagram = &_web_get_datagram;
	backend.open_bidirectional_stream = &_web_open_bidirectional_stream;
	backend.stream_write = &_web_stream_write;
	backend.stream_finish = &_web_stream_finish;
	backend.stream_get_available_bytes = &_web_stream_available;
	backend.stream_read = &_web_stream_read;
	backend.stream_is_finished = &_web_stream_is_finished;
	backend.stream_close = &_web_stream_close;
	// QUICClient/HTTP3Client backend pointers stay null on web — those
	// classes aren't usable from the browser (no raw QUIC).
}

void unregister_quic_picoquic_backend() {
	WebTransportPeer::create_session_backend_func = nullptr;
	WebTransportPeer::destroy_session_backend_func = nullptr;
	WebTransportPeer::session_state_func = nullptr;
	WebTransportPeer::set_session_state_func = nullptr;
	WebTransportPeer::send_wt_datagram_func = nullptr;
	WebTransportPeer::send_wt_stream_func = nullptr;
	WebTransportPeer::client_stream_backend = WebTransportPeer::ClientStreamBackend();
}

#endif // GODOT_QUIC_WEB_BACKEND
