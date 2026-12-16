module otlphttp

import base.clock as bclock
import base.context as bctx
import base.errors
import observe
import observe.logs
import observe.traces
import sync
import sync.stdatomic
import time

struct OutageCollector {
mut:
	down       u64 // 1 = collector down (503 Retry-After: 2), 0 = healthy (200 OK)
	calls      u64
	max_body   u64
	mtx        &sync.Mutex = unsafe { nil }
	seen_paths []string
}

fn new_outage_collector() OutageCollector {
	return OutageCollector{
		down: 1
		mtx:  sync.new_mutex()
	}
}

fn (mut c OutageCollector) destroy() {
	if c.mtx != unsafe { nil } {
		c.mtx.destroy()
		unsafe { free(c.mtx) }
		c.mtx = unsafe { nil }
	}
}

fn outage_send_cb(user_data voidptr, req RequestView, mut _ []u8, mut _ bctx.Context) !HttpReply {
	mut c := unsafe { &OutageCollector(user_data) }
	stdatomic.add_u64(&c.calls, 1)
	c.mtx.lock()
	if u64(req.body.len) > c.max_body {
		c.max_body = u64(req.body.len)
	}
	c.mtx.unlock()
	if stdatomic.load_u64(&c.down) != 0 {
		return HttpReply{
			status_code:  503
			content_type: protobuf_content_type
			retry_after:  '2'
			body_len:     0
		}
	}
	return HttpReply{
		status_code:  200
		content_type: protobuf_content_type
		body_len:     0
	}
}

struct MpscCounters {
mut:
	submitted  u64
	enqueued   u64
	dropped    u64
	closed_err u64
}

struct MpscProducerArg {
	id        int
	is_span   bool
	count     int
	span_sink traces.SpanSinkRef
	log_sink  logs.LogSinkRef
mut:
	counters &MpscCounters = unsafe { nil }
}

fn mpsc_producer_worker(arg &MpscProducerArg) {
	mut raw_tid := [16]u8{}
	raw_tid[0] = u8(arg.id + 1)
	mut raw_sid := [8]u8{}
	raw_sid[0] = u8(arg.id + 1)
	ts_start := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 9, .manual) or { panic(err) }
	ts_end := bclock.new_timestamp(1_735_689_601, 0, 0, .utc_z, 9, .manual) or { panic(err) }
	mut cnt := arg.counters

	for i := 0; i < arg.count; i++ {
		if arg.is_span {
			raw_tid[15] = u8((i & 0x7f) + 1)
			raw_sid[7] = u8((i & 0x7f) + 1)
			tid := observe.trace_id_from_bytes(raw_tid) or { panic(err) }
			sid := observe.span_id_from_bytes(raw_sid) or { panic(err) }
			tc := observe.new_trace_context(tid, sid, observe.trace_flags(0x01), false) or {
				panic(err)
			}
			span := traces.SpanView{
				scope_name: 'outage.worker'
				name:       'POST /v1/work-item-payload-0123456789abcdef0123456789abcdef'
				kind:       .server
				trace_ctx:  tc
				start_time: ts_start
				end_time:   ts_end
				status:     .ok
			}
			stdatomic.add_u64(&cnt.submitted, 1)
			if _ := arg.span_sink.write(span) {
				stdatomic.add_u64(&cnt.enqueued, 1)
			} else {
				code := errors.code_of(err)
				errors.destroy_error(err)
				if code == err_queue_full {
					stdatomic.add_u64(&cnt.dropped, 1)
				} else if code == err_closed {
					stdatomic.add_u64(&cnt.closed_err, 1)
				}
			}
		} else {
			rec := logs.LogRecordView{
				timestamp: ts_start
				level:     .info
				target:    'outage.worker'
				message:   'worker log entry payload-0123456789abcdef0123456789abcdef0123456789'
			}
			stdatomic.add_u64(&cnt.submitted, 1)
			if _ := arg.log_sink.write(rec) {
				stdatomic.add_u64(&cnt.enqueued, 1)
			} else {
				code := errors.code_of(err)
				errors.destroy_error(err)
				if code == err_queue_full {
					stdatomic.add_u64(&cnt.dropped, 1)
				} else if code == err_closed {
					stdatomic.add_u64(&cnt.closed_err, 1)
				}
			}
		}
		if (i & 31) == 0 {
			time.sleep(50 * time.microsecond)
		}
	}
}

// Acceptance Proof 1: Collector down 60s on virtual clock with max_queue_bytes = 1 MiB
// and concurrent MPSC producers under TSan and LSan.
// Verifies reserved bytes NEVER exceed 1 MiB and strict counter conservation holds.
fn test_law_collector_down_60s_1mib_mpsc_tsan_and_conservation() {
	queue_cap := u64(1_048_576) // 1 MiB
	batch_cap := u64(16_384)
	wall := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 0, .manual) or { panic(err) }
	mut mc := bclock.new_manual_clock(wall, 1_000_000_000) or { panic(err) }
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc) or { panic(err) }
	mono_src := mc.monotonic_source() or { panic(err) }

	mut col := new_outage_collector()
	defer {
		col.destroy()
	}

	mut exp := new_exporter_with_config(Config{
		limits:        Limits{
			max_queue_bytes: queue_cap
			max_batch_bytes: batch_cap
			max_reply_bytes: 4096
			max_attempts:    3
		}
		service_name:  'outage-service'
		scope_name:    'outage.worker'
		retry_base_ms: 500
		retry_max_ms:  5_000
		jitter_seed:   2026
		clock:         clk
	}, TransportRef{
		send_fn:   outage_send_cb
		user_data: &col
	}) or { panic(err) }
	defer {
		exp.destroy()
	}

	ss := exp.span_sink() or { panic(err) }
	ls := exp.log_sink() or { panic(err) }

	mut cnt := &MpscCounters{}
	mut arg0 := &MpscProducerArg{
		id:        0
		is_span:   true
		count:     4500
		span_sink: ss
		log_sink:  ls
		counters:  cnt
	}
	mut arg1 := &MpscProducerArg{
		id:        1
		is_span:   true
		count:     4500
		span_sink: ss
		log_sink:  ls
		counters:  cnt
	}
	mut arg2 := &MpscProducerArg{
		id:        2
		is_span:   false
		count:     4500
		span_sink: ss
		log_sink:  ls
		counters:  cnt
	}
	mut arg3 := &MpscProducerArg{
		id:        3
		is_span:   false
		count:     4500
		span_sink: ss
		log_sink:  ls
		counters:  cnt
	}
	defer {
		unsafe {
			free(arg0)
			free(arg1)
			free(arg2)
			free(arg3)
			free(cnt)
		}
	}

	t0 := spawn mpsc_producer_worker(arg0)
	t1 := spawn mpsc_producer_worker(arg1)
	t2 := spawn mpsc_producer_worker(arg2)
	t3 := spawn mpsc_producer_worker(arg3)

	// Wait until producers have started populating the queue before starting the 60s virtual outage ticks.
	for stdatomic.load_u64(&cnt.enqueued) < 200 {
		time.sleep(200 * time.microsecond)
	}

	mut ctx := bctx.background_with_clock(mono_src) or { panic(err) }

	// Simulate 60 seconds of collector outage on virtual clock (1s per tick).
	for _ in 0 .. 60 {
		rep := exp.drain(mut ctx) or { panic(err) }
		assert rep.reserved_bytes <= queue_cap
		assert rep.peak_reserved_bytes <= queue_cap
		assert rep.reserved_bytes == rep.constructing_bytes + rep.queued_bytes +
			rep.inflight_bytes + rep.retry_bytes
		mc.advance(time.second) or { panic(err) }
		time.sleep(200 * time.microsecond)
	}

	// Wait for all concurrent producers to finish before bringing collector back up.
	t0.wait()
	t1.wait()
	t2.wait()
	t3.wait()

	// Collector recovers at t = 60s -> advance past any Retry-After and drain completely.
	stdatomic.store_u64(&col.down, 0)
	mc.advance(5 * time.second) or { panic(err) }
	final_rep := exp.drain(mut ctx) or { panic(err) }

	assert final_rep.peak_reserved_bytes <= queue_cap
	assert final_rep.reserved_bytes == 0
	assert final_rep.pending_bytes == 0
	assert final_rep.pending_records == 0
	assert final_rep.dropped_local == stdatomic.load_u64(&cnt.dropped)
	assert final_rep.dropped_local > 0 // Confirm saturation actually occurred
	assert final_rep.sent > 0 // Confirm recovery drained remaining records
	assert final_rep.rejected > 0 // Confirm 503 exhaustion accounted cleanly
	assert col.max_body <= batch_cap

	// Exact record conservation law: submitted == sent + rejected + dropped_local + unknown_outcome + pending
	total_sub := stdatomic.load_u64(&cnt.submitted)
	assert total_sub == 18000
	accounted := final_rep.sent + final_rep.rejected + final_rep.dropped_local +
		final_rep.unknown_outcome + final_rep.pending_records
	assert accounted == total_sub
	assert stdatomic.load_u64(&cnt.closed_err) == 0
}

// Law 2: Tight queue cap (2 KiB) under heavy concurrent MPSC contention + concurrent drainer.
fn test_law_pre_construction_reservation_tight_cap() {
	tight_cap := u64(2048)
	mut col := new_outage_collector()
	defer {
		col.destroy()
	}
	stdatomic.store_u64(&col.down, 0)

	mut exp := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: tight_cap
			max_batch_bytes: 1024
			max_reply_bytes: 512
			max_attempts:    1
		}
		service_name: 'tight-cap'
	}, TransportRef{
		send_fn:   outage_send_cb
		user_data: &col
	}) or { panic(err) }
	defer {
		exp.destroy()
	}

	ss := exp.span_sink() or { panic(err) }
	ls := exp.log_sink() or { panic(err) }
	mut cnt := &MpscCounters{}
	mut a0 := &MpscProducerArg{
		id:        10
		is_span:   true
		count:     400
		span_sink: ss
		log_sink:  ls
		counters:  cnt
	}
	mut a1 := &MpscProducerArg{
		id:        11
		is_span:   false
		count:     400
		span_sink: ss
		log_sink:  ls
		counters:  cnt
	}
	defer {
		unsafe {
			free(a0)
			free(a1)
			free(cnt)
		}
	}
	t0 := spawn mpsc_producer_worker(a0)
	t1 := spawn mpsc_producer_worker(a1)

	mut ctx := bctx.background()
	for _ in 0 .. 20 {
		rep := exp.drain(mut ctx) or { panic(err) }
		assert rep.peak_reserved_bytes <= tight_cap
		time.sleep(100 * time.microsecond)
	}
	t0.wait()
	t1.wait()

	final_rep := exp.drain(mut ctx) or { panic(err) }
	assert final_rep.peak_reserved_bytes <= tight_cap
	assert final_rep.reserved_bytes == 0
	assert final_rep.pending_bytes == 0
	assert final_rep.sent + final_rep.rejected + final_rep.dropped_local +
		final_rep.unknown_outcome == stdatomic.load_u64(&cnt.submitted)
}

// Law 3: Quiescence & teardown safety under concurrent producers + close() + destroy().
fn test_law_close_quiescence_under_concurrent_producers() {
	mut col := new_outage_collector()
	defer {
		col.destroy()
	}
	stdatomic.store_u64(&col.down, 0)

	mut exp := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 16384
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    1
		}
		service_name: 'quiesce'
	}, TransportRef{
		send_fn:   outage_send_cb
		user_data: &col
	}) or { panic(err) }

	ss := exp.span_sink() or { panic(err) }
	ls := exp.log_sink() or { panic(err) }
	mut cnt := &MpscCounters{}
	mut a0 := &MpscProducerArg{
		id:        20
		is_span:   true
		count:     500
		span_sink: ss
		log_sink:  ls
		counters:  cnt
	}
	mut a1 := &MpscProducerArg{
		id:        21
		is_span:   false
		count:     500
		span_sink: ss
		log_sink:  ls
		counters:  cnt
	}
	defer {
		unsafe {
			free(a0)
			free(a1)
			free(cnt)
		}
	}
	t0 := spawn mpsc_producer_worker(a0)
	t1 := spawn mpsc_producer_worker(a1)

	mut waited := 0
	for stdatomic.load_u64(&cnt.enqueued) == 0 && stdatomic.load_u64(&cnt.dropped) == 0
		&& waited < 20000 {
		time.sleep(50 * time.microsecond)
		waited++
	}
	assert waited < 20000
	// close() marks closed and waits for in-progress producer callbacks to quiesce.
	exp.close()
	assert exp.is_closed()

	// Wait for producer threads to finish hitting err_closed before destroying storage.
	t0.wait()
	t1.wait()

	// Idempotent close() and destroy().
	exp.close()
	exp.destroy()
	exp.destroy()
	assert stdatomic.load_u64(&cnt.submitted) == 1000
}

struct LawSleepRec {
mut:
	mc     &bclock.ManualClock = unsafe { nil }
	delays []u64
}

fn (mut r LawSleepRec) destroy() {
	if r.delays.cap > 0 {
		unsafe { r.delays.free() }
	}
}

fn law_sleep_cb(user_data voidptr, delay_ns u64, mut _ bctx.Context) ! {
	mut r := unsafe { &LawSleepRec(user_data) }
	if r.delays.len < r.delays.cap {
		r.delays << delay_ns
	}
	r.mc.advance(time.Duration(i64(delay_ns)))!
}

fn law_always_503_cb(_ voidptr, _ RequestView, mut _ []u8, mut _ bctx.Context) !HttpReply {
	return HttpReply{
		status_code:  503
		content_type: protobuf_content_type
		body_len:     0
	}
}

// Law 4: Deterministic seeded exponential backoff reproducibility.
fn test_law_deterministic_seeded_backoff() {
	wall := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 0, .manual) or { panic(err) }
	mut mc1 := bclock.new_manual_clock(wall, 1_000_000) or { panic(err) }
	defer {
		mc1.destroy()
	}
	mut mc2 := bclock.new_manual_clock(wall, 1_000_000) or { panic(err) }
	defer {
		mc2.destroy()
	}
	mut rec1 := LawSleepRec{
		mc:     &mc1
		delays: []u64{cap: 8}
	}
	defer {
		rec1.destroy()
	}
	mut rec2 := LawSleepRec{
		mc:     &mc2
		delays: []u64{cap: 8}
	}
	defer {
		rec2.destroy()
	}

	mut e1 := new_exporter_with_config(Config{
		limits:        Limits{
			max_queue_bytes: 4096
			max_batch_bytes: 2048
			max_reply_bytes: 512
			max_attempts:    4
		}
		service_name:  'det'
		retry_base_ms: 100
		retry_max_ms:  1000
		jitter_seed:   777
		sleep_fn:      law_sleep_cb
		sleep_data:    &rec1
	}, TransportRef{
		send_fn:   law_always_503_cb
		user_data: unsafe { nil }
	}) or { panic(err) }
	defer {
		e1.destroy()
	}
	mut e2 := new_exporter_with_config(Config{
		limits:        Limits{
			max_queue_bytes: 4096
			max_batch_bytes: 2048
			max_reply_bytes: 512
			max_attempts:    4
		}
		service_name:  'det'
		retry_base_ms: 100
		retry_max_ms:  1000
		jitter_seed:   777
		sleep_fn:      law_sleep_cb
		sleep_data:    &rec2
	}, TransportRef{
		send_fn:   law_always_503_cb
		user_data: unsafe { nil }
	}) or { panic(err) }
	defer {
		e2.destroy()
	}
	ls1 := e1.log_sink() or { panic(err) }
	ls2 := e2.log_sink() or { panic(err) }
	ts := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 9, .manual) or { panic(err) }
	rec := logs.LogRecordView{
		timestamp: ts
		level:     .info
		target:    's'
		message:   'x'
	}
	ls1.write(rec) or { panic(err) }
	ls2.write(rec) or { panic(err) }
	mut ctx1 := bctx.background_with_clock(mc1.monotonic_source() or { panic(err) }) or {
		panic(err)
	}
	mut ctx2 := bctx.background_with_clock(mc2.monotonic_source() or { panic(err) }) or {
		panic(err)
	}
	_ = e1.drain(mut ctx1) or { panic(err) }
	_ = e2.drain(mut ctx2) or { panic(err) }
	assert rec1.delays.len == 3
	assert rec2.delays.len == 3
	for i := 0; i < 3; i++ {
		assert rec1.delays[i] == rec2.delays[i]
		assert rec1.delays[i] >= 50_000_000 // equal jitter lower bound for attempt 1 (base/2)
		assert rec1.delays[i] <= 1_000_000_000 // capped at retry_max_ms
	}
}
