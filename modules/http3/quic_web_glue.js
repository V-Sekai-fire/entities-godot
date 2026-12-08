/**
 * WebTransport browser-native glue for Godot's http3 module.
 *
 * On the web platform, picoquic is NOT compiled. Instead, the browser's
 * built-in WebTransport API handles the QUIC + HTTP/3 + WT session stack.
 * This JS library is registered via env.AddJSLibraries in SCsub and
 * exposes C-callable functions that the web backend invokes.
 */

const GodotWebTransport = {
	$GodotWebTransport__deps: [],
	$GodotWebTransport: {
		// Datagrams carry latest-wins state, so a full queue drops its oldest entry.
		MAX_QUEUED_DATAGRAMS: 256,
		sessions: {},
		next_session_id: 1,
		// HTTP3Client requests the browser runs: id -> { state, status, body }.
		fetches: {},
		next_fetch_id: 1,

		// The discovery document gives each hash as base64url text; the constructor takes bytes.
		decode_base64url: function (p_text) {
			let base64 = p_text.replace(/-/g, '+').replace(/_/g, '/');
			while (base64.length % 4 !== 0) {
				base64 += '=';
			}
			const binary = atob(base64);
			const bytes = new Uint8Array(binary.length);
			for (let i = 0; i < binary.length; i++) {
				bytes[i] = binary.charCodeAt(i);
			}
			return bytes;
		},

		get_stream: function (p_session_id, p_stream_id) {
			const session = GodotWebTransport.sessions[p_session_id];
			return session ? session.streams[p_stream_id] || null : null;
		},

		read_datagrams: function (p_session) {
			const reader = p_session.transport.datagrams.readable.getReader();
			p_session.datagram_reader = reader;
			const read_next = function () {
				reader.read().then(function (p_result) {
					if (p_result.done) {
						return;
					}
					const queue = p_session.datagrams_in;
					if (queue.length >= GodotWebTransport.MAX_QUEUED_DATAGRAMS) {
						queue.shift();
					}
					queue.push(new Uint8Array(p_result.value));
					read_next();
				}, function () {
					// The session closed; its closed promise reports that.
				});
			};
			read_next();
		},

		read_stream: function (p_stream, p_readable) {
			const reader = p_readable.getReader();
			p_stream.reader = reader;
			const read_next = function () {
				reader.read().then(function (p_result) {
					if (p_result.done) {
						p_stream.remote_finished = true;
						return;
					}
					const chunk = new Uint8Array(p_result.value);
					p_stream.chunks_in.push(chunk);
					p_stream.available += chunk.length;
					read_next();
				}, function () {
					p_stream.remote_finished = true;
					p_stream.failed = true;
				});
			};
			read_next();
		},

		// Writes and the FIN go out in call order, after the browser has created the stream.
		enqueue_write: function (p_stream, p_action) {
			p_stream.pending = p_stream.pending.then(function () {
				return p_stream.writer ? p_action(p_stream.writer) : undefined;
			}).catch(function () {
				p_stream.failed = true;
			});
		},
	},

	/**
	 * Open a WebTransport session. p_hashes is a comma-separated list of
	 * base64url SHA-256 certificate hashes, possibly empty.
	 * Returns a session ID (> 0) on success, 0 on failure.
	 */
	godot_wt_connect__proxy: 'sync',
	godot_wt_connect__sig: 'iiiii',
	godot_wt_connect: function (p_url_ptr, p_url_len, p_hashes_ptr, p_hashes_len) {
		const url = UTF8ToString(p_url_ptr, p_url_len);
		const hash_text = p_hashes_len > 0 ? UTF8ToString(p_hashes_ptr, p_hashes_len) : '';
		try {
			const options = {};
			const hashes = hash_text.split(',').filter(function (p_hash) {
				return p_hash.length > 0;
			});
			if (hashes.length > 0) {
				options['serverCertificateHashes'] = hashes.map(function (p_hash) {
					return { 'algorithm': 'sha-256', 'value': GodotWebTransport.decode_base64url(p_hash) };
				});
			}
			const transport = new WebTransport(url, options);
			const id = GodotWebTransport.next_session_id++;
			const session = {
				transport: transport,
				datagrams_in: [],
				datagram_writer: null,
				datagram_reader: null,
				streams: {},
				next_stream_id: 1,
				connected: false,
				closed: false,
			};
			GodotWebTransport.sessions[id] = session;
			const mark_closed = function () {
				session.connected = false;
				session.closed = true;
			};
			transport.ready.then(function () {
				if (!session.closed) {
					session.connected = true;
					session.datagram_writer = transport.datagrams.writable.getWriter();
				}
			}, mark_closed);
			transport.closed.then(mark_closed, mark_closed);
			GodotWebTransport.read_datagrams(session);
			return id;
		} catch (e) {
			// eslint-disable-next-line no-console
			console.error('godot_wt_connect failed:', e);
			return 0;
		}
	},

	godot_wt_is_connected__proxy: 'sync',
	godot_wt_is_connected__sig: 'ii',
	godot_wt_is_connected: function (p_id) {
		const session = GodotWebTransport.sessions[p_id];
		return session && session.connected ? 1 : 0;
	},

	godot_wt_is_closed__proxy: 'sync',
	godot_wt_is_closed__sig: 'ii',
	godot_wt_is_closed: function (p_id) {
		const session = GodotWebTransport.sessions[p_id];
		return !session || session.closed ? 1 : 0;
	},

	/**
	 * Send an unreliable datagram. Returns 0 on success.
	 */
	godot_wt_send_datagram__proxy: 'sync',
	godot_wt_send_datagram__sig: 'iiii',
	godot_wt_send_datagram: function (p_id, p_data_ptr, p_data_len) {
		const session = GodotWebTransport.sessions[p_id];
		if (!session || !session.connected || !session.datagram_writer) {
			return 1;
		}
		const data = HEAPU8.slice(p_data_ptr, p_data_ptr + p_data_len);
		session.datagram_writer.write(data).catch(function () {
			// A datagram may be dropped; that is its contract.
		});
		return 0;
	},

	godot_wt_datagram_count__proxy: 'sync',
	godot_wt_datagram_count__sig: 'ii',
	godot_wt_datagram_count: function (p_id) {
		const session = GodotWebTransport.sessions[p_id];
		return session ? session.datagrams_in.length : 0;
	},

	/**
	 * Size of the oldest queued datagram, or -1 if none is queued.
	 */
	godot_wt_next_datagram_size__proxy: 'sync',
	godot_wt_next_datagram_size__sig: 'ii',
	godot_wt_next_datagram_size: function (p_id) {
		const session = GodotWebTransport.sessions[p_id];
		if (!session || session.datagrams_in.length === 0) {
			return -1;
		}
		return session.datagrams_in[0].length;
	},

	/**
	 * Pop the oldest queued datagram into the buffer. Returns the length
	 * written, or -1 if none is queued.
	 */
	godot_wt_recv_datagram__proxy: 'sync',
	godot_wt_recv_datagram__sig: 'iiii',
	godot_wt_recv_datagram: function (p_id, p_buf_ptr, p_buf_max) {
		const session = GodotWebTransport.sessions[p_id];
		if (!session || session.datagrams_in.length === 0) {
			return -1;
		}
		const datagram = session.datagrams_in.shift();
		const len = Math.min(datagram.length, p_buf_max);
		HEAPU8.set(datagram.subarray(0, len), p_buf_ptr);
		return len;
	},

	/**
	 * Open a bidirectional stream. Returns a stream ID (> 0) at once; the
	 * browser creates the stream asynchronously and writes wait for it.
	 * Returns 0 if the session is not open.
	 */
	godot_wt_stream_open__proxy: 'sync',
	godot_wt_stream_open__sig: 'ii',
	godot_wt_stream_open: function (p_id) {
		const session = GodotWebTransport.sessions[p_id];
		if (!session || !session.connected) {
			return 0;
		}
		const stream_id = session.next_stream_id++;
		const stream = {
			writer: null,
			reader: null,
			chunks_in: [],
			available: 0,
			remote_finished: false,
			failed: false,
			pending: null,
		};
		stream.pending = session.transport.createBidirectionalStream().then(function (p_bidirectional) {
			stream.writer = p_bidirectional.writable.getWriter();
			GodotWebTransport.read_stream(stream, p_bidirectional.readable);
		}, function () {
			stream.failed = true;
			stream.remote_finished = true;
		});
		session.streams[stream_id] = stream;
		return stream_id;
	},

	godot_wt_stream_write__proxy: 'sync',
	godot_wt_stream_write__sig: 'iiiii',
	godot_wt_stream_write: function (p_id, p_stream_id, p_data_ptr, p_data_len) {
		const stream = GodotWebTransport.get_stream(p_id, p_stream_id);
		if (!stream || stream.failed) {
			return 1;
		}
		const data = HEAPU8.slice(p_data_ptr, p_data_ptr + p_data_len);
		GodotWebTransport.enqueue_write(stream, function (p_writer) {
			return p_writer.write(data);
		});
		return 0;
	},

	godot_wt_stream_finish__proxy: 'sync',
	godot_wt_stream_finish__sig: 'iii',
	godot_wt_stream_finish: function (p_id, p_stream_id) {
		const stream = GodotWebTransport.get_stream(p_id, p_stream_id);
		if (!stream || stream.failed) {
			return 1;
		}
		GodotWebTransport.enqueue_write(stream, function (p_writer) {
			return p_writer.close();
		});
		return 0;
	},

	godot_wt_stream_available__proxy: 'sync',
	godot_wt_stream_available__sig: 'iii',
	godot_wt_stream_available: function (p_id, p_stream_id) {
		const stream = GodotWebTransport.get_stream(p_id, p_stream_id);
		return stream ? stream.available : 0;
	},

	/**
	 * Copy up to p_buf_max received bytes into the buffer. Returns the length.
	 */
	godot_wt_stream_read__proxy: 'sync',
	godot_wt_stream_read__sig: 'iiiii',
	godot_wt_stream_read: function (p_id, p_stream_id, p_buf_ptr, p_buf_max) {
		const stream = GodotWebTransport.get_stream(p_id, p_stream_id);
		if (!stream) {
			return 0;
		}
		let written = 0;
		while (written < p_buf_max && stream.chunks_in.length > 0) {
			const chunk = stream.chunks_in[0];
			const len = Math.min(chunk.length, p_buf_max - written);
			HEAPU8.set(chunk.subarray(0, len), p_buf_ptr + written);
			written += len;
			if (len === chunk.length) {
				stream.chunks_in.shift();
			} else {
				stream.chunks_in[0] = chunk.subarray(len);
			}
		}
		stream.available -= written;
		return written;
	},

	/**
	 * 1 once the server has finished the stream (or it failed) and every
	 * received byte has been read.
	 */
	godot_wt_stream_is_finished__proxy: 'sync',
	godot_wt_stream_is_finished__sig: 'iii',
	godot_wt_stream_is_finished: function (p_id, p_stream_id) {
		const stream = GodotWebTransport.get_stream(p_id, p_stream_id);
		if (!stream) {
			return 1;
		}
		return stream.remote_finished && stream.available === 0 ? 1 : 0;
	},

	godot_wt_stream_close__proxy: 'sync',
	godot_wt_stream_close__sig: 'vii',
	godot_wt_stream_close: function (p_id, p_stream_id) {
		const session = GodotWebTransport.sessions[p_id];
		const stream = session ? session.streams[p_stream_id] : null;
		if (!stream) {
			return;
		}
		delete session.streams[p_stream_id];
		if (stream.reader) {
			stream.reader.cancel().catch(function () {});
		}
		if (stream.writer) {
			stream.writer.abort().catch(function () {});
		}
	},

	/*
	 * HTTP3Client on the web: the browser runs the request with fetch(), as it runs WebTransport,
	 * since a page cannot open raw QUIC. Returns a request ID (> 0), or 0 when fetch is missing.
	 */
	godot_h3_fetch_start__proxy: 'sync',
	godot_h3_fetch_start__sig: 'iii',
	godot_h3_fetch_start: function (p_url_ptr, p_url_len) {
		if (typeof fetch !== 'function') {
			return 0;
		}
		const url = UTF8ToString(p_url_ptr, p_url_len);
		const id = GodotWebTransport.next_fetch_id++;
		const request = { state: 0, status: 0, body: new Uint8Array(0) };
		GodotWebTransport.fetches[id] = request;
		fetch(url).then(function (p_response) {
			request.status = p_response.status;
			return p_response.arrayBuffer();
		}).then(function (p_buffer) {
			request.body = new Uint8Array(p_buffer);
			request.state = 1;
		}, function () {
			request.state = -1;
		});
		return id;
	},

	// 0 in flight, 1 done, -1 failed or unknown.
	godot_h3_fetch_state__proxy: 'sync',
	godot_h3_fetch_state__sig: 'ii',
	godot_h3_fetch_state: function (p_id) {
		const request = GodotWebTransport.fetches[p_id];
		return request ? request.state : -1;
	},

	godot_h3_fetch_status__proxy: 'sync',
	godot_h3_fetch_status__sig: 'ii',
	godot_h3_fetch_status: function (p_id) {
		const request = GodotWebTransport.fetches[p_id];
		return request ? request.status : 0;
	},

	godot_h3_fetch_body_size__proxy: 'sync',
	godot_h3_fetch_body_size__sig: 'ii',
	godot_h3_fetch_body_size: function (p_id) {
		const request = GodotWebTransport.fetches[p_id];
		return request && request.state === 1 ? request.body.length : 0;
	},

	// Copies at most p_buffer_max body bytes; returns how many.
	godot_h3_fetch_body__proxy: 'sync',
	godot_h3_fetch_body__sig: 'iiii',
	godot_h3_fetch_body: function (p_id, p_buffer, p_buffer_max) {
		const request = GodotWebTransport.fetches[p_id];
		if (!request || request.state !== 1) {
			return 0;
		}
		const count = Math.min(request.body.length, p_buffer_max);
		HEAPU8.set(request.body.subarray(0, count), p_buffer);
		return count;
	},

	godot_h3_fetch_free__proxy: 'sync',
	godot_h3_fetch_free__sig: 'vi',
	godot_h3_fetch_free: function (p_id) {
		delete GodotWebTransport.fetches[p_id];
	},

	godot_wt_close__proxy: 'sync',
	godot_wt_close__sig: 'vi',
	godot_wt_close: function (p_id) {
		const session = GodotWebTransport.sessions[p_id];
		if (!session) {
			return;
		}
		delete GodotWebTransport.sessions[p_id];
		session.closed = true;
		try {
			session.transport.close();
		} catch (e) {
			// Closing a session that never opened throws; it is gone either way.
		}
	},
};

autoAddDeps(GodotWebTransport, '$GodotWebTransport');
mergeInto(LibraryManager.library, GodotWebTransport);
