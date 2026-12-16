// Module otlphttp provides a non-blocking, explicit-lifetime OTLP/HTTP Protobuf
// exporter for traces (/v1/traces) and logs (/v1/logs) with caller-injected
// TransportRef, pre-construction MPSC byte reservation, RFC 9110 Retry-After
// and deterministic backoff, and bounded reply decompression.
module otlphttp

import base.context as bctx
import base.errors
import observe
import observe.logs
import observe.traces
import sync
import time

pub const version = '0.1.0'

// Allocated error-code range for radoxv/otlphttp: 264000..265999 (root module: 264001..264099).
pub const err_invalid_config = 264001
pub const err_uninitialized = 264002
pub const err_closed = 264003
pub const err_invalid_record = 264004
pub const err_record_too_large = 264005
pub const err_queue_full = 264006
pub const err_drainer_busy = 264007
pub const err_invalid_context = 264008
pub const err_canceled = 264009
pub const err_deadline_exceeded = 264010
pub const err_encode_failed = 264011
pub const err_reply_too_large = 264012
pub const err_unsupported_encoding = 264013
pub const err_corrupt_reply = 264014
pub const err_invalid_retry_after = 264015
pub const err_transport_failed = 264016
pub const err_reentrant_export = 264017
pub const err_clock_domain_mismatch = 264018

pub const default_traces_path = '/v1/traces'
pub const default_logs_path = '/v1/logs'
pub const protobuf_content_type = 'application/x-protobuf'
pub const default_retry_base_ms = i64(100)
pub const default_retry_max_ms = i64(5_000)
pub const default_max_retry_after_ms = i64(60_000)
pub const default_max_reply_expansion_ratio = u32(20)

const max_safe_buffer_bytes = u64(1) << 30 // 1 GiB upper sanity cap for single batch/reply buffers

// Limits configures mandatory hard ceilings for queue memory, HTTP batch size,
// decompressed reply size, and retry attempts. Zero values fail closed.
pub struct Limits {
pub:
	max_queue_bytes u64
	max_batch_bytes u64
	max_reply_bytes u64
	max_attempts    int
}

// validate verifies that all Limits fields are strictly positive and consistent.
pub fn (l Limits) validate() ! {
	if l.max_queue_bytes == 0 || l.max_batch_bytes == 0 || l.max_reply_bytes == 0
		|| l.max_attempts <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'exporter limits must be strictly positive')
	}
	if l.max_batch_bytes > l.max_queue_bytes {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_batch_bytes must not exceed max_queue_bytes')
	}
	if l.max_batch_bytes > max_safe_buffer_bytes || l.max_reply_bytes > max_safe_buffer_bytes {
		return errors.new_literal(err_invalid_config, .invalid_input, 'batch or reply byte limit exceeds supported buffer cap')
	}
}

// ResourceAttr defines an explicit OTLP Resource string attribute.
pub struct ResourceAttr {
pub:
	key   string
	value string
}

// SleepFn is an optional caller-injected retry wait callback (e.g. for virtual
// clocks in deterministic tests). Returning an error defers the retry cleanly.
pub type SleepFn = fn (user_data voidptr, delay_ns u64, mut ctx bctx.Context) !

// Config configures an OTLP/HTTP Exporter with explicit Resource metadata,
// endpoint paths, retry backoff parameters, and reply decompression caps.
// Limits.max_queue_bytes bounds the logical pre-construction reserved payload
// and scope byte budget (constructing + queued + inflight + retry). Queue ring
// metadata and the single drainer's workspace (<= max_batch_bytes request body
// plus <= max_reply_raw_bytes reply buffer) are separately bounded by Limits.
pub struct Config {
pub:
	limits                    Limits
	resource_attrs            []ResourceAttr
	service_name              string
	scope_name                string
	scope_version             string
	traces_path               string
	logs_path                 string
	retry_base_ms             i64
	retry_max_ms              i64
	max_retry_after_ms        i64
	jitter_seed               u64
	max_reply_raw_bytes       u64
	max_reply_expansion_ratio u32
	clock                     observe.ClockRef
	sleep_fn                  SleepFn = unsafe { nil }
	sleep_data                voidptr
}

// RequestView is a non-owning view of an outgoing OTLP/HTTP POST request.
// All fields are valid only for the duration of SendFn.
pub struct RequestView {
pub:
	method       string
	path         string
	content_type string
	body         []u8
}

// HttpReply reports the HTTP status, headers, and raw response byte count
// written into reply_buf by SendFn.
// Ownership contract under -gc none: content_type, content_encoding, and
// retry_after are transport-owned borrowed views valid until the next SendFn
// invocation or Exporter.destroy(); otlphttp reads them synchronously and never
// frees them. On 200 OK, an empty content_type skips media-type checking, while
// any non-empty content_type must match application/x-protobuf (case-insensitive,
// OWS-trimmed, optional ';' parameters permitted without control bytes or invalid
// UTF-8). raw_body_bytes == 0 indicates the full raw reply length equals
// body_len; any positive raw_body_bytes != u64(body_len) marks a truncated reply.
pub struct HttpReply {
pub:
	status_code      int
	content_type     string
	content_encoding string
	retry_after      string
	body_len         int
	raw_body_bytes   u64
}

// SendFn is the caller-injected synchronous HTTP transport callback invoked by
// drain() outside all Exporter locks.
// reply_buf is fixed-capacity exporter-owned storage (len == max_reply_raw_bytes):
// SendFn must write at most reply_buf.len bytes in place and must not reallocate
// or replace reply_buf. Returned errors are disposed via base.errors.destroy_error
// and must follow base.errors ownership conventions (literal or StructuredError).
pub type SendFn = fn (user_data voidptr, req RequestView, mut reply_buf []u8, mut ctx bctx.Context) !HttpReply

// TransportRef is a zero-boxing borrowed handle to an HTTP transport callback.
// Caller must keep user_data alive until Exporter.destroy() completes.
pub struct TransportRef {
pub:
	send_fn   SendFn = unsafe { nil }
	user_data voidptr
}

// is_valid reports whether t holds a non-nil send_fn callback.
pub fn (t TransportRef) is_valid() bool {
	return t.send_fn != unsafe { nil }
}

// ExportReport summarizes cumulative delivery counters, current byte
// reservation buckets, and whether a retry was deferred by deadline/clock.
pub struct ExportReport {
pub:
	sent                u64
	rejected            u64
	dropped_local       u64
	unknown_outcome     u64
	pending_bytes       u64
	pending_records     u64
	reserved_bytes      u64
	peak_reserved_bytes u64
	constructing_bytes  u64
	queued_bytes        u64
	inflight_bytes      u64
	retry_bytes         u64
	attempts            u64
	retry_deferred      bool
	next_retry_delay_ns u64
}

// PartialSuccess represents a decoded OTLP Export*ServiceResponse partial_success.
pub struct PartialSuccess {
pub mut:
	rejected      i64
	error_message string
}

// destroy releases PartialSuccess owned memory idempotently under -gc none.
pub fn (mut p PartialSuccess) destroy() {
	if p.error_message.len > 0 {
		unsafe { p.error_message.free() }
	}
	p.error_message = ''
	p.rejected = 0
}

enum SignalKind {
	traces
	logs
}

struct PendingBatch {
mut:
	active          bool
	signal          SignalKind
	scope_name      string
	records         []QueuedRecord
	reserved_bytes  u64
	attempts        int
	parked_at_ns    u64
	retry_delay_ns  u64
	clock_domain_id u64
}

fn (mut b PendingBatch) destroy() {
	for i := 0; i < b.records.len; i++ {
		b.records[i].destroy()
	}
	if b.records.cap > 0 {
		unsafe { b.records.free() }
	}
	if b.scope_name.len > 0 {
		unsafe { b.scope_name.free() }
	}
	b.active = false
	b.records = []QueuedRecord{}
	b.scope_name = ''
	b.reserved_bytes = 0
	b.attempts = 0
	b.parked_at_ns = 0
	b.retry_delay_ns = 0
	b.clock_domain_id = 0
}

struct ExporterState {
	limits                    Limits
	resource_wire             []u8
	scope_name                string
	scope_version             string
	traces_path               string
	logs_path                 string
	retry_base_ms             i64
	retry_max_ms              i64
	max_retry_after_ms        i64
	jitter_seed               u64
	max_reply_raw_bytes       u64
	max_reply_expansion_ratio u32
	clock                     observe.ClockRef
	transport                 TransportRef
	sleep_fn                  SleepFn = unsafe { nil }
	sleep_data                voidptr
mut:
	mtx                  &sync.Mutex = unsafe { nil }
	closed               bool
	destroy_pending      bool
	active_producers     int
	active_closers       int
	drainer_active       bool
	drainer_tid          u64
	constructing_bytes   u64
	queued_bytes         u64
	inflight_bytes       u64
	retry_bytes          u64
	inflight_records     u64
	active_retry_records u64
	peak_reserved_bytes  u64
	sent                 u64
	rejected             u64
	dropped_local        u64
	unknown_outcome      u64
	attempts             u64
	rng_state            u64
	trace_q              RecordQueue
	log_q                RecordQueue
	trace_retry          PendingBatch
	log_retry            PendingBatch
	reply_buf            []u8
}

// Exporter is a thread-safe, single-owner OTLP/HTTP exporter handle.
// Call close() and destroy() idempotently under -gc none after all producer
// callbacks referencing span_sink()/log_sink() have ceased.
pub struct Exporter {
mut:
	state &ExporterState = unsafe { nil }
}

fn has_control_bytes(s string) bool {
	for i := 0; i < s.len; i++ {
		b := s[i]
		if b < 0x20 || b == 0x7f {
			return true
		}
	}
	return false
}

fn is_ascii_hex_digit(b u8) bool {
	return (b >= `0` && b <= `9`) || (b >= `A` && b <= `F`) || (b >= `a` && b <= `f`)
}

fn validate_http_path(path string) ! {
	if path == '' || path[0] != `/` || (path.len >= 2 && path[1] == `/`) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid OTLP/HTTP endpoint path')
	}
	for i := 0; i < path.len; i++ {
		b := path[i]
		if b <= 0x20 || b >= 0x7f || b == `#` || b == `\\` || b == `"` || b == `<` || b == `>`
			|| b == `[` || b == `]` || b == `{` || b == `}` || b == `|` || b == `^`
			|| b == u8(0x60) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'OTLP/HTTP endpoint path contains forbidden or control bytes')
		}
		if b == `%` {
			if path.len - i < 3 || !is_ascii_hex_digit(path[i + 1])
				|| !is_ascii_hex_digit(path[i + 2]) {
				return errors.new_literal(err_invalid_config, .invalid_input, 'OTLP/HTTP endpoint path contains malformed percent-encoding')
			}
			i += 2
		}
	}
}

fn validate_resource_attrs(service_name string, attrs []ResourceAttr) ! {
	if service_name != '' {
		if !observe.is_valid_utf8(service_name) || has_control_bytes(service_name) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid service_name')
		}
	}
	for i := 0; i < attrs.len; i++ {
		a := attrs[i]
		if a.key == '' || !observe.is_valid_utf8(a.key) || has_control_bytes(a.key) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid resource attribute key')
		}
		if !observe.is_valid_utf8(a.value) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid UTF-8 in resource attribute value')
		}
		if a.key == 'service.name' && has_control_bytes(a.value) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid service.name in resource_attrs')
		}
		if service_name != '' && a.key == 'service.name' {
			return errors.new_literal(err_invalid_config, .invalid_input, 'duplicate service.name in resource_attrs')
		}
		for j := 0; j < i; j++ {
			if attrs[j].key == a.key {
				return errors.new_literal(err_invalid_config, .invalid_input, 'duplicate resource attribute key')
			}
		}
	}
}

fn clone_str_safe(s string) string {
	if s == '' {
		return ''
	}
	return s.clone()
}

fn build_exporter(cfg Config, send TransportRef, require_resource bool) !Exporter {
	cfg.limits.validate()!
	if !send.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'nil transport send_fn')
	}
	if require_resource && cfg.service_name.len == 0 && cfg.resource_attrs.len == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'explicit service_name or resource_attrs required')
	}
	validate_resource_attrs(cfg.service_name, cfg.resource_attrs)!
	if cfg.scope_name.len > 0
		&& (!observe.is_valid_utf8(cfg.scope_name) || has_control_bytes(cfg.scope_name)) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid scope_name')
	}
	if cfg.scope_version.len > 0
		&& (!observe.is_valid_utf8(cfg.scope_version) || has_control_bytes(cfg.scope_version)) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid scope_version')
	}
	traces_path := if cfg.traces_path.len > 0 { cfg.traces_path } else { default_traces_path }
	logs_path := if cfg.logs_path.len > 0 { cfg.logs_path } else { default_logs_path }
	validate_http_path(traces_path)!
	validate_http_path(logs_path)!

	if cfg.retry_base_ms < 0 || cfg.retry_max_ms < 0 || cfg.max_retry_after_ms < 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'negative retry backoff or Retry-After cap duration')
	}
	if cfg.retry_max_ms < cfg.retry_base_ms {
		return errors.new_literal(err_invalid_config, .invalid_input, 'retry_max_ms must be >= retry_base_ms')
	}
	if cfg.retry_base_ms == 0 && cfg.retry_max_ms > 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'retry_base_ms must be positive when retry_max_ms > 0')
	}
	max_ms_safe := max_i64 / i64(1_000_000)
	if cfg.retry_max_ms > max_ms_safe || cfg.max_retry_after_ms > max_ms_safe {
		return errors.new_literal(err_invalid_config, .invalid_input, 'retry backoff or Retry-After cap overflows nanoseconds')
	}
	retry_base_ms := if cfg.retry_base_ms == 0 && cfg.retry_max_ms == 0 {
		default_retry_base_ms
	} else {
		cfg.retry_base_ms
	}
	retry_max_ms := if cfg.retry_base_ms == 0 && cfg.retry_max_ms == 0 {
		default_retry_max_ms
	} else {
		cfg.retry_max_ms
	}
	max_retry_after_ms := if cfg.max_retry_after_ms > 0 {
		cfg.max_retry_after_ms
	} else if retry_max_ms > default_max_retry_after_ms {
		retry_max_ms
	} else {
		default_max_retry_after_ms
	}

	max_reply_raw := if cfg.max_reply_raw_bytes > 0 {
		cfg.max_reply_raw_bytes
	} else {
		cfg.limits.max_reply_bytes
	}
	if max_reply_raw > max_safe_buffer_bytes {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_reply_raw_bytes exceeds supported buffer cap')
	}
	max_ratio := if cfg.max_reply_expansion_ratio > 0 {
		cfg.max_reply_expansion_ratio
	} else {
		default_max_reply_expansion_ratio
	}

	mut res_wire := encode_resource_wire(cfg.service_name, cfg.resource_attrs)!
	mut ok := false
	defer {
		if !ok {
			if res_wire.cap > 0 {
				unsafe { res_wire.free() }
			}
		}
	}
	// Ensure the static Resource envelope alone does not already consume >= max_batch_bytes.
	min_env := calc_batch_request_size(u64(res_wire.len), cfg.scope_name, cfg.scope_version,
		0)!
	if min_env >= cfg.limits.max_batch_bytes {
		return errors.new_literal(err_invalid_config, .invalid_input, 'resource envelope exceeds max_batch_bytes')
	}

	mut scope_name_copy := clone_str_safe(cfg.scope_name)
	mut scope_ver_copy := clone_str_safe(cfg.scope_version)
	mut traces_path_copy := clone_str_safe(traces_path)
	mut logs_path_copy := clone_str_safe(logs_path)
	defer {
		if !ok {
			if scope_name_copy.len > 0 {
				unsafe { scope_name_copy.free() }
			}
			if scope_ver_copy.len > 0 {
				unsafe { scope_ver_copy.free() }
			}
			if traces_path_copy.len > 0 {
				unsafe { traces_path_copy.free() }
			}
			if logs_path_copy.len > 0 {
				unsafe { logs_path_copy.free() }
			}
		}
	}

	st := &ExporterState{
		limits:                    cfg.limits
		resource_wire:             res_wire
		scope_name:                scope_name_copy
		scope_version:             scope_ver_copy
		traces_path:               traces_path_copy
		logs_path:                 logs_path_copy
		retry_base_ms:             retry_base_ms
		retry_max_ms:              retry_max_ms
		max_retry_after_ms:        max_retry_after_ms
		jitter_seed:               cfg.jitter_seed
		max_reply_raw_bytes:       max_reply_raw
		max_reply_expansion_ratio: max_ratio
		clock:                     cfg.clock
		transport:                 send
		sleep_fn:                  cfg.sleep_fn
		sleep_data:                cfg.sleep_data
		mtx:                       sync.new_mutex()
		rng_state:                 cfg.jitter_seed
	}
	ok = true
	return Exporter{
		state: st
	}
}

// new_exporter constructs an OTLP/HTTP Exporter with validated Limits, caller-injected
// TransportRef, and standard OTLP/HTTP endpoint paths (/v1/traces, /v1/logs).
// For explicit OTLP Resource attributes and service.name, use new_exporter_with_config.
pub fn new_exporter(l Limits, send TransportRef) !Exporter {
	return build_exporter(Config{
		limits: l
	}, send, false)
}

// new_exporter_with_config constructs an OTLP/HTTP Exporter with explicit Resource
// attributes (requiring non-empty service_name or resource_attrs) and full Config.
pub fn new_exporter_with_config(cfg Config, send TransportRef) !Exporter {
	return build_exporter(cfg, send, true)
}

// span_sink returns a non-blocking borrowed SpanSinkRef bound to e.
// The returned sink expires when e is closed or destroyed; never use after e.destroy().
pub fn (e Exporter) span_sink() !traces.SpanSinkRef {
	if e.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized exporter')
	}
	mut st := unsafe { &ExporterState(e.state) }
	st.mtx.lock()
	is_closed := st.closed
	st.mtx.unlock()
	if is_closed {
		return errors.new_literal(err_closed, .closed, 'exporter is closed')
	}
	return traces.new_span_sink_ref(exporter_span_write_cb, exporter_sink_flush_cb, voidptr(st))
}

// log_sink returns a non-blocking borrowed LogSinkRef bound to e.
// The returned sink expires when e is closed or destroyed; never use after e.destroy().
pub fn (e Exporter) log_sink() !logs.LogSinkRef {
	if e.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized exporter')
	}
	mut st := unsafe { &ExporterState(e.state) }
	st.mtx.lock()
	is_closed := st.closed
	st.mtx.unlock()
	if is_closed {
		return errors.new_literal(err_closed, .closed, 'exporter is closed')
	}
	return logs.new_log_sink_ref(exporter_log_write_cb, exporter_sink_flush_cb, voidptr(st))
}

// is_closed reports whether e is uninitialized or has been closed.
pub fn (e Exporter) is_closed() bool {
	if e.state == unsafe { nil } {
		return true
	}
	mut st := unsafe { &ExporterState(e.state) }
	st.mtx.lock()
	closed := st.closed
	st.mtx.unlock()
	return closed
}

// report returns a thread-safe snapshot of current delivery counters and byte reservations.
pub fn (e Exporter) report() ExportReport {
	if e.state == unsafe { nil } {
		return ExportReport{}
	}
	return snapshot_report(e.state, false, 0)
}

fn snapshot_report(st &ExporterState, retry_deferred bool, next_retry_delay_ns u64) ExportReport {
	mut s := unsafe { &ExporterState(st) }
	s.mtx.lock()
	c_bytes := s.constructing_bytes
	q_bytes := s.queued_bytes
	i_bytes := s.inflight_bytes
	r_bytes := s.retry_bytes
	peak := s.peak_reserved_bytes
	sent := s.sent
	rejected := s.rejected
	dropped := s.dropped_local
	unknown := s.unknown_outcome
	attempts := s.attempts
	mut pending_recs := u64(s.trace_q.count) + u64(s.log_q.count) + s.inflight_records +
		s.active_retry_records
	if s.trace_retry.active {
		pending_recs += u64(s.trace_retry.records.len)
	}
	if s.log_retry.active {
		pending_recs += u64(s.log_retry.records.len)
	}
	s.mtx.unlock()
	reserved := c_bytes + q_bytes + i_bytes + r_bytes
	pending := q_bytes + i_bytes + r_bytes
	return ExportReport{
		sent:                sent
		rejected:            rejected
		dropped_local:       dropped
		unknown_outcome:     unknown
		pending_bytes:       pending
		pending_records:     pending_recs
		reserved_bytes:      reserved
		peak_reserved_bytes: peak
		constructing_bytes:  c_bytes
		queued_bytes:        q_bytes
		inflight_bytes:      i_bytes
		retry_bytes:         r_bytes
		attempts:            attempts
		retry_deferred:      retry_deferred
		next_retry_delay_ns: next_retry_delay_ns
	}
}

// close marks e closed and waits for all active sink callbacks and any active
// drainer to finish (quiescence). Strictly idempotent. Callers must not invoke
// close() concurrently with or after destroy() on the single-owner handle.
pub fn (mut e Exporter) close() {
	if e.state == unsafe { nil } {
		return
	}
	mut st := e.state
	self_tid := sync.thread_id()
	st.mtx.lock()
	st.closed = true
	reentrant_drainer := st.drainer_active && st.drainer_tid == self_tid
	if reentrant_drainer {
		st.mtx.unlock()
		return
	}
	st.active_closers++
	st.mtx.unlock()
	for {
		st.mtx.lock()
		done := st.active_producers == 0 && !st.drainer_active
		if done {
			st.active_closers--
			st.mtx.unlock()
			break
		}
		st.mtx.unlock()
		time.sleep(100 * time.microsecond)
	}
}

fn free_exporter_state(st_ptr &ExporterState) {
	if st_ptr == unsafe { nil } {
		return
	}
	mut st := unsafe { &ExporterState(st_ptr) }
	st.trace_q.destroy()
	st.log_q.destroy()
	st.trace_retry.destroy()
	st.log_retry.destroy()
	if st.resource_wire.cap > 0 {
		unsafe { st.resource_wire.free() }
	}
	if st.reply_buf.cap > 0 {
		unsafe { st.reply_buf.free() }
	}
	if st.scope_name.len > 0 {
		unsafe { st.scope_name.free() }
	}
	if st.scope_version.len > 0 {
		unsafe { st.scope_version.free() }
	}
	if st.traces_path.len > 0 {
		unsafe { st.traces_path.free() }
	}
	if st.logs_path.len > 0 {
		unsafe { st.logs_path.free() }
	}
	if st.mtx != unsafe { nil } {
		st.mtx.destroy()
		unsafe { free(st.mtx) }
		st.mtx = unsafe { nil }
	}
	unsafe { free(st) }
}

// destroy closes e (waiting for quiescence) and releases all owned heap buffers.
// Single-owner contract: callers must ensure no new close(), drain(), report(),
// or sink-acquisition calls begin concurrently with or after destroy().
// If invoked re-entrantly from inside an active drainer callback (SendFn or
// SleepFn), reclamation is safely deferred until drain() exits and all active
// producers and already-registered close() waiters have quiesced. Strictly
// idempotent under -gc none.
pub fn (mut e Exporter) destroy() {
	if e.state == unsafe { nil } {
		return
	}
	mut st := e.state
	e.state = unsafe { nil }
	self_tid := sync.thread_id()
	st.mtx.lock()
	st.closed = true
	reentrant_drainer := st.drainer_active && st.drainer_tid == self_tid
	if reentrant_drainer {
		st.destroy_pending = true
		st.mtx.unlock()
		return
	}
	st.mtx.unlock()
	for {
		st.mtx.lock()
		done := st.active_producers == 0 && !st.drainer_active && st.active_closers == 0
		st.mtx.unlock()
		if done {
			break
		}
		time.sleep(100 * time.microsecond)
	}
	free_exporter_state(st)
}
