module otlphttp

import base.errors
import observe.logs
import observe.traces
import sync

struct QueuedRecord {
mut:
	payload        []u8
	scope_name     string
	reserved_bytes u64
}

fn (mut r QueuedRecord) destroy() {
	if r.payload.cap > 0 {
		unsafe { r.payload.free() }
	}
	if r.scope_name.len > 0 {
		unsafe { r.scope_name.free() }
	}
	r.payload = []u8{}
	r.scope_name = ''
	r.reserved_bytes = 0
}

struct RecordQueue {
mut:
	items []QueuedRecord
	head  int
	count int
}

fn (mut q RecordQueue) push(rec QueuedRecord) {
	if q.count == q.items.len {
		new_cap := if q.items.len == 0 { 16 } else { q.items.len * 2 }
		mut next := []QueuedRecord{len: new_cap, cap: new_cap}
		for i := 0; i < q.count; i++ {
			idx := (q.head + i) % q.items.len
			next[i] = q.items[idx]
			q.items[idx] = QueuedRecord{}
		}
		if q.items.cap > 0 {
			unsafe { q.items.free() }
		}
		q.items = next
		q.head = 0
	}
	tail := (q.head + q.count) % q.items.len
	q.items[tail] = rec
	q.count++
}

fn (q &RecordQueue) is_empty() bool {
	return q.count == 0
}

fn (q &RecordQueue) peek_scope() string {
	return q.items[q.head].scope_name
}

fn (q &RecordQueue) peek_payload_len() int {
	return q.items[q.head].payload.len
}

fn (mut q RecordQueue) pop() QueuedRecord {
	rec := q.items[q.head]
	q.items[q.head] = QueuedRecord{}
	q.head = (q.head + 1) % q.items.len
	q.count--
	return rec
}

fn (mut q RecordQueue) destroy() {
	if q.items.len > 0 {
		for i := 0; i < q.count; i++ {
			idx := (q.head + i) % q.items.len
			q.items[idx].destroy()
		}
	}
	if q.items.cap > 0 {
		unsafe { q.items.free() }
	}
	q.items = []QueuedRecord{}
	q.head = 0
	q.count = 0
}

fn exporter_sink_flush_cb(user_data voidptr) ! {
	if user_data == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized exporter sink')
	}
	mut st := unsafe { &ExporterState(user_data) }
	st.mtx.lock()
	closed := st.closed
	st.mtx.unlock()
	if closed {
		return errors.new_literal(err_closed, .closed, 'exporter is closed')
	}
	// Non-blocking by design: network export is driven exclusively by drain(mut ctx).
}

// enter_producer enforces closed-state rejection, quiescence accounting, and
// blocks re-entrant transport telemetry emitted by the active drainer thread.
fn enter_producer(mut st ExporterState) ! {
	self_tid := sync.thread_id()
	st.mtx.lock()
	if st.closed {
		st.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'exporter is closed')
	}
	if st.drainer_active && st.drainer_tid == self_tid {
		st.dropped_local++
		st.mtx.unlock()
		return errors.new_literal(err_reentrant_export, .conflict, 're-entrant telemetry emission from transport drainer rejected')
	}
	st.active_producers++
	st.mtx.unlock()
}

fn leave_producer(mut st ExporterState) {
	st.mtx.lock()
	st.active_producers--
	st.mtx.unlock()
}

// reserve_constructing atomically reserves entry_bytes BEFORE allocation/encoding
// so constructing + queued + inflight + retry <= max_queue_bytes always holds.
fn reserve_constructing(mut st ExporterState, entry_bytes u64) ! {
	st.mtx.lock()
	if st.closed {
		st.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'exporter is closed')
	}
	used := st.constructing_bytes + st.queued_bytes + st.inflight_bytes + st.retry_bytes
	if entry_bytes > st.limits.max_queue_bytes || used > st.limits.max_queue_bytes - entry_bytes {
		st.dropped_local++
		st.mtx.unlock()
		return errors.new_literal(err_queue_full, .limit_exceeded, 'exporter queue full; newest record dropped')
	}
	st.constructing_bytes += entry_bytes
	now_used := used + entry_bytes
	if now_used > st.peak_reserved_bytes {
		st.peak_reserved_bytes = now_used
	}
	st.mtx.unlock()
}

fn release_constructing(mut st ExporterState, entry_bytes u64) {
	st.mtx.lock()
	st.constructing_bytes -= entry_bytes
	st.mtx.unlock()
}

fn commit_record(mut st ExporterState, sig SignalKind, rec QueuedRecord) ! {
	entry_bytes := rec.reserved_bytes
	st.mtx.lock()
	if st.closed {
		st.constructing_bytes -= entry_bytes
		st.dropped_local++
		st.mtx.unlock()
		mut doomed := rec
		doomed.destroy()
		return errors.new_literal(err_closed, .closed, 'exporter closed during enqueue')
	}
	st.constructing_bytes -= entry_bytes
	st.queued_bytes += entry_bytes
	if sig == .traces {
		st.trace_q.push(rec)
	} else {
		st.log_q.push(rec)
	}
	st.mtx.unlock()
}

fn effective_scope(record_scope string, default_scope string) string {
	if record_scope != '' {
		return record_scope
	}
	return default_scope
}

fn exporter_span_write_cb(user_data voidptr, span traces.SpanView) ! {
	if user_data == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized exporter span sink')
	}
	mut st := unsafe { &ExporterState(user_data) }
	enter_producer(mut st)!
	defer {
		leave_producer(mut st)
	}

	// Step 1: Validate and compute exact encoded byte size BEFORE any heap allocation.
	wire_len := calc_span_wire_size(span)!
	eff_scope := effective_scope(span.scope_name, st.scope_name)
	entry_bytes := checked_add_u64(wire_len, u64(eff_scope.len))!
	rec_field_len := len_delimited_field_len(2, wire_len)!
	min_batch_len := calc_batch_request_size(u64(st.resource_wire.len), eff_scope, st.scope_version,
		rec_field_len)!

	// Step 2: Reject oversized single records explicitly before reserving.
	if min_batch_len > st.limits.max_batch_bytes || entry_bytes > st.limits.max_queue_bytes
		|| min_batch_len > st.limits.max_queue_bytes {
		st.mtx.lock()
		st.rejected++
		st.mtx.unlock()
		return errors.new_literal(err_record_too_large, .limit_exceeded, 'single span exceeds max_batch_bytes or max_queue_bytes')
	}

	// Step 3: Atomically reserve constructing_bytes under lock BEFORE allocating/encoding.
	reserve_constructing(mut st, entry_bytes)!
	mut committed := false
	defer {
		if !committed {
			release_constructing(mut st, entry_bytes)
		}
	}

	// Step 4: Allocate exact-sized buffer and encode outside the mutex.
	mut payload := []u8{len: int(wire_len)}
	mut scope_copy := clone_str_safe(eff_scope)
	mut encoded_ok := false
	defer {
		if !encoded_ok {
			if payload.cap > 0 {
				unsafe { payload.free() }
			}
			if scope_copy.len > 0 {
				unsafe { scope_copy.free() }
			}
		}
	}
	_ = encode_span_into(span, mut payload)!
	rec := QueuedRecord{
		payload:        payload
		scope_name:     scope_copy
		reserved_bytes: entry_bytes
	}
	encoded_ok = true
	// Commit transitions constructing_bytes -> queued_bytes (or releases both on close).
	committed = true
	commit_record(mut st, .traces, rec)!
}

fn exporter_log_write_cb(user_data voidptr, rec logs.LogRecordView) ! {
	if user_data == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized exporter log sink')
	}
	mut st := unsafe { &ExporterState(user_data) }
	enter_producer(mut st)!
	defer {
		leave_producer(mut st)
	}

	// Step 1: Validate and compute exact encoded byte size BEFORE any heap allocation.
	wire_len := calc_log_wire_size(rec)!
	eff_scope := effective_scope(rec.target, st.scope_name)
	entry_bytes := checked_add_u64(wire_len, u64(eff_scope.len))!
	rec_field_len := len_delimited_field_len(2, wire_len)!
	min_batch_len := calc_batch_request_size(u64(st.resource_wire.len), eff_scope, st.scope_version,
		rec_field_len)!

	// Step 2: Reject oversized single records explicitly before reserving.
	if min_batch_len > st.limits.max_batch_bytes || entry_bytes > st.limits.max_queue_bytes
		|| min_batch_len > st.limits.max_queue_bytes {
		st.mtx.lock()
		st.rejected++
		st.mtx.unlock()
		return errors.new_literal(err_record_too_large, .limit_exceeded, 'single log record exceeds max_batch_bytes or max_queue_bytes')
	}

	// Step 3: Atomically reserve constructing_bytes under lock BEFORE allocating/encoding.
	reserve_constructing(mut st, entry_bytes)!
	mut committed := false
	defer {
		if !committed {
			release_constructing(mut st, entry_bytes)
		}
	}

	// Step 4: Allocate exact-sized buffer and encode outside the mutex.
	mut payload := []u8{len: int(wire_len)}
	mut scope_copy := clone_str_safe(eff_scope)
	mut encoded_ok := false
	defer {
		if !encoded_ok {
			if payload.cap > 0 {
				unsafe { payload.free() }
			}
			if scope_copy.len > 0 {
				unsafe { scope_copy.free() }
			}
		}
	}
	_ = encode_log_into(rec, mut payload)!
	qrec := QueuedRecord{
		payload:        payload
		scope_name:     scope_copy
		reserved_bytes: entry_bytes
	}
	encoded_ok = true
	committed = true
	commit_record(mut st, .logs, qrec)!
}
