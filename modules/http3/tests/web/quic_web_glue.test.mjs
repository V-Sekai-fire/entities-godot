// Runs modules/http3/quic_web_glue.js under Node against a fake WebTransport.
//
// Emscripten turns each library function into source text with Function.prototype.toString and
// places it in the module scope, next to HEAPU8, UTF8ToString and the `$`-prefixed state object.
// The loader below does the same, so the functions see the names they see in the browser. The
// fake WebTransport uses Node's own WHATWG streams, so a second getReader() on a locked stream
// throws as it does in a browser.
//
// Run: node --test modules/http3/tests/web/

import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

const GLUE_PATH = new URL('../../quic_web_glue.js', import.meta.url);

const unhandled_rejections = [];
process.on('unhandledRejection', (reason) => unhandled_rejections.push(reason));

function settle() {
	return new Promise((resolve) => setTimeout(resolve, 20));
}

class FakeWebTransport {
	constructor(url, options) {
		FakeWebTransport.instances.push(this);
		this.url = url;
		this.options = options;
		this.sent_datagrams = [];
		this.streams_opened = 0;
		this.datagrams = {
			readable: new ReadableStream({
				start: (controller) => {
					this.datagram_controller = controller;
				},
			}),
			writable: new WritableStream({
				write: (chunk) => {
					this.sent_datagrams.push(Uint8Array.from(chunk));
				},
			}),
		};
		this.ready = settle();
		this.closed = new Promise((resolve) => {
			this.resolve_closed = resolve;
		});
	}

	// The reply arrives on the same stream as the request, after the request's FIN. The reply
	// is split in two chunks so a reader that takes only the first one fails.
	async createBidirectionalStream() {
		this.streams_opened++;
		const request_chunks = [];
		let reply_controller;
		const readable = new ReadableStream({
			start: (controller) => {
				reply_controller = controller;
			},
		});
		const writable = new WritableStream({
			write: (chunk) => {
				request_chunks.push(Buffer.from(chunk));
			},
			close: () => {
				const reply = Buffer.from(`ACK ${Buffer.concat(request_chunks).toString()}`);
				setTimeout(() => {
					reply_controller.enqueue(new Uint8Array(reply.subarray(0, 4)));
					reply_controller.enqueue(new Uint8Array(reply.subarray(4)));
					reply_controller.close();
				}, 5);
			},
		});
		return { readable, writable };
	}

	close() {
		this.resolve_closed({ closeCode: 0, reason: '' });
	}
}
FakeWebTransport.instances = [];

// A flat heap with a bump allocator stands in for the module's linear memory.
function make_heap() {
	const heap = new Uint8Array(1 << 20);
	let top = 16;
	return {
		heap,
		put(bytes) {
			const ptr = top;
			heap.set(bytes, ptr);
			top += bytes.length + 8;
			return ptr;
		},
		alloc(size) {
			const ptr = top;
			top += size + 8;
			return ptr;
		},
	};
}

function load_glue() {
	const source = readFileSync(GLUE_PATH, 'utf8');
	const collected = {};
	const collect = new Function('mergeInto', 'LibraryManager', 'autoAddDeps', 'addToLibrary', source);
	collect((target, library) => Object.assign(target, library), { library: collected }, () => {},
		(library) => Object.assign(collected, library));

	const memory = make_heap();
	const decoder = new TextDecoder();
	const declarations = [];
	const functions = [];
	for (const [key, value] of Object.entries(collected)) {
		if (key.includes('__')) {
			continue; // __sig, __proxy and __deps are build metadata.
		}
		if (key.startsWith('$')) {
			const members = Object.entries(value).map(([name, member]) =>
				`${JSON.stringify(name)}: ${typeof member === 'function' ? member.toString() : JSON.stringify(member)}`);
			declarations.push(`const ${key.slice(1)} = {${members.join(',\n')}};`);
		} else if (typeof value === 'function') {
			functions.push(`${key}: ${value.toString()}`);
		}
	}
	const body = `${declarations.join('\n')}\nreturn {${functions.join(',\n')}};`;
	const library = new Function('HEAPU8', 'UTF8ToString', 'WebTransport', body)(memory.heap,
		(ptr, length) => decoder.decode(memory.heap.subarray(ptr, ptr + length)), FakeWebTransport);
	return { library, memory };
}

function connect(glue, url, hashes) {
	const url_bytes = Buffer.from(url);
	const hash_bytes = Buffer.from(hashes.join(','));
	const id = glue.library.godot_wt_connect(glue.memory.put(url_bytes), url_bytes.length,
		glue.memory.put(hash_bytes), hash_bytes.length);
	assert.ok(id > 0, 'godot_wt_connect returns a session id');
	return { id, transport: FakeWebTransport.instances.at(-1) };
}

const URL_TEXT = 'https://127.0.0.1:4433/wt';

test('the certificate hashes reach the WebTransport constructor', async () => {
	const glue = load_glue();
	// 0xfb and 0xff put '-' and '_' in the base64url text, which atob() rejects.
	const digest = Buffer.alloc(32, 0xfb);
	digest.fill(0xff, 16);
	const text = digest.toString('base64url');
	assert.match(text, /-/);
	assert.match(text, /_/);
	assert.doesNotMatch(text, /=/);

	const { id, transport } = connect(glue, URL_TEXT, [text]);
	assert.equal(transport.url, URL_TEXT);
	const hashes = transport.options?.serverCertificateHashes;
	assert.ok(Array.isArray(hashes), 'serverCertificateHashes is passed');
	assert.equal(hashes.length, 1);
	assert.equal(hashes[0].algorithm, 'sha-256');
	assert.deepEqual(Buffer.from(hashes[0].value), digest);
	await settle();
	assert.equal(glue.library.godot_wt_is_connected(id), 1);
});

test('every datagram after the first is received, and the queue keeps the newest', async () => {
	const glue = load_glue();
	const { id, transport } = connect(glue, URL_TEXT, []);
	await settle();
	const rejections_before = unhandled_rejections.length;

	const total = 300;
	for (let index = 0; index < total; index++) {
		transport.datagram_controller.enqueue(Uint8Array.of(index & 0xff, index >> 8));
	}
	await settle();
	assert.equal(unhandled_rejections.length, rejections_before, 'reading datagrams raised no error');

	const count = glue.library.godot_wt_datagram_count?.(id) ?? 0;
	assert.ok(count > 1, `more than one datagram is queued (got ${count})`);
	assert.ok(count < total, 'the inbound queue is bounded');
	const received = [];
	const buffer = glue.memory.alloc(64);
	for (;;) {
		const size = glue.library.godot_wt_next_datagram_size(id);
		if (size < 0) {
			break;
		}
		assert.equal(glue.library.godot_wt_recv_datagram(id, buffer, 64), size);
		received.push(glue.memory.heap[buffer] | (glue.memory.heap[buffer + 1] << 8));
	}
	assert.equal(received.length, count);
	assert.equal(received.at(-1), total - 1, 'the newest datagram is kept');
	assert.deepEqual(received, Array.from({ length: count }, (_, index) => total - count + index));
});

test('a request on a bidirectional stream gets its reply on that stream', async () => {
	const glue = load_glue();
	const { id, transport } = connect(glue, URL_TEXT, []);
	await settle();
	assert.equal(typeof glue.library.godot_wt_stream_open, 'function', 'the glue opens streams');

	// Written before the browser has created the stream: the glue must queue it.
	const stream_id = glue.library.godot_wt_stream_open(id);
	assert.ok(stream_id > 0);
	const request = Buffer.from('GRAB 7');
	assert.equal(glue.library.godot_wt_stream_write(id, stream_id, glue.memory.put(request), request.length), 0);
	assert.equal(glue.library.godot_wt_stream_finish(id, stream_id), 0);
	assert.equal(glue.library.godot_wt_stream_is_finished(id, stream_id), 0);
	await settle();
	assert.equal(transport.streams_opened, 1);

	const available = glue.library.godot_wt_stream_available(id, stream_id);
	assert.equal(available, 'ACK GRAB 7'.length);
	const buffer = glue.memory.alloc(available);
	assert.equal(glue.library.godot_wt_stream_read(id, stream_id, buffer, available), available);
	assert.equal(Buffer.from(glue.memory.heap.subarray(buffer, buffer + available)).toString(), 'ACK GRAB 7');
	assert.equal(glue.library.godot_wt_stream_is_finished(id, stream_id), 1);
	glue.library.godot_wt_stream_close(id, stream_id);
	assert.equal(glue.library.godot_wt_stream_available(id, stream_id), 0);
});

// HTTP3Client on the web: the browser runs the request with fetch(), as the cube sandbox page fetches
// its discovery document before it opens WebTransport.
function fake_fetch(reply) {
	const calls = [];
	globalThis.fetch = (url) => {
		calls.push(url);
		return new Promise((resolve, reject) => setTimeout(() => (reply.fail ? reject(new TypeError('network'))
			: resolve({ status: reply.status, arrayBuffer: async () => new TextEncoder().encode(reply.body).buffer })), 5));
	};
	return calls;
}

function start_fetch(glue, url) {
	const bytes = Buffer.from(url);
	return glue.library.godot_h3_fetch_start(glue.memory.put(bytes), bytes.length);
}

test('an HTTP3Client request on the web is a browser fetch, with its status and whole body', async () => {
	const glue = load_glue();
	const body = '{"serverCertificateHashes":[{"algorithm":"sha-256","value":"wkvVgDq63s81gDhFIif-AmaFaWMYGWSFxo4sY2YlqU4"}]}';
	const calls = fake_fetch({ status: 200, body });
	const id = start_fetch(glue, 'https://zone.example.org/cert-hash');
	assert.ok(id > 0, 'godot_h3_fetch_start returns a request id');
	assert.deepEqual(calls, ['https://zone.example.org/cert-hash']);
	assert.equal(glue.library.godot_h3_fetch_state(id), 0, 'in flight until the reply arrives');
	await settle();
	assert.equal(glue.library.godot_h3_fetch_state(id), 1);
	assert.equal(glue.library.godot_h3_fetch_status(id), 200);
	const size = glue.library.godot_h3_fetch_body_size(id);
	assert.equal(size, Buffer.byteLength(body));
	const buffer = glue.memory.alloc(size);
	assert.equal(glue.library.godot_h3_fetch_body(id, buffer, size), size);
	assert.equal(Buffer.from(glue.memory.heap.subarray(buffer, buffer + size)).toString(), body);
	glue.library.godot_h3_fetch_free(id);
	assert.equal(glue.library.godot_h3_fetch_state(id), -1, 'a freed request is gone');
});

test('a failed fetch reports -1, and a body copy never passes the buffer it is given', async () => {
	const glue = load_glue();
	fake_fetch({ fail: true });
	const failed = start_fetch(glue, 'https://zone.example.org/cert-hash');
	await settle();
	assert.equal(glue.library.godot_h3_fetch_state(failed), -1);
	assert.equal(glue.library.godot_h3_fetch_body_size(failed), 0);

	fake_fetch({ status: 404, body: 'not here' });
	const missing = start_fetch(glue, 'https://zone.example.org/nope');
	await settle();
	assert.equal(glue.library.godot_h3_fetch_status(missing), 404, 'an HTTP error is a reply, not a failure');
	const buffer = glue.memory.alloc(8);
	glue.memory.heap[buffer + 3] = 0xaa;
	assert.equal(glue.library.godot_h3_fetch_body(missing, buffer, 3), 3);
	assert.equal(glue.memory.heap[buffer + 3], 0xaa, 'no byte past the buffer is written');
});

test('planted: with no fetch in the page, a request fails at once', () => {
	const glue = load_glue();
	const saved = globalThis.fetch;
	globalThis.fetch = undefined;
	try {
		assert.equal(start_fetch(glue, 'https://zone.example.org/cert-hash'), 0);
	} finally {
		globalThis.fetch = saved;
	}
});
