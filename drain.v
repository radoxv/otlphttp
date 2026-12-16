module otlphttp

import base.clock as bclock
import base.context as bctx
import base.errors
import sync
import tasks.resilience
import time

const ns_per_sec = u64(1_000_000_000)
const max_retry_after_secs = max_u64 / ns_per_sec

fn remaining_retry_delay_ns(parked_at_ns u64, retry_delay_ns u64, now_ns u64) u64 {
	if now_ns <= parked_at_ns {
		return retry_delay_ns
	}
	elapsed := now_ns - parked_at_ns
	if elapsed >= retry_delay_ns {
		return u64(0)
	}
	return retry_delay_ns - elapsed
}

fn is_leap_year_greg(y int) bool {
	return (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
}

fn days_in_month_greg(y int, m int) int {
	return match m {
		1, 3, 5, 7, 8, 10, 12 { 31 }
		4, 6, 9, 11 { 30 }
		2 {
			if is_leap_year_greg(y) { 29 } else { 28 }
		}
		else { 0 }
	}
}

fn days_from_civil_greg(y i64, m i64, d i64) i64 {
	yr := if m <= 2 { y - 1 } else { y }
	era := if yr >= 0 { yr / 400 } else { (yr - 399) / 400 }
	yoe := yr - era * 400
	mp := if m > 2 { m - 3 } else { m + 9 }
	doy := (153 * mp + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

fn parse_2_ascii_digits(s string, pos int) int {
	if pos < 0 || s.len - pos < 2 {
		return -1
	}
	b0 := s[pos]
	b1 := s[pos + 1]
	if b0 < `0` || b0 > `9` || b1 < `0` || b1 > `9` {
		return -1
	}
	return int(b0 - `0`) * 10 + int(b1 - `0`)
}

fn parse_4_ascii_digits(s string, pos int) int {
	if pos < 0 || s.len - pos < 4 {
		return -1
	}
	mut val := 0
	for i := 0; i < 4; i++ {
		b := s[pos + i]
		if b < `0` || b > `9` {
			return -1
		}
		val = val * 10 + int(b - `0`)
	}
	return val
}

fn match_3_ascii(s string, pos int, a u8, b u8, c u8) bool {
	return pos >= 0 && s.len - pos >= 3 && s[pos] == a && s[pos + 1] == b && s[pos + 2] == c
}

fn parse_imf_weekday(s string, pos int) int {
	// 0 = Sun, 1 = Mon, ..., 6 = Sat
	if match_3_ascii(s, pos, `S`, `u`, `n`) {
		return 0
	}
	if match_3_ascii(s, pos, `M`, `o`, `n`) {
		return 1
	}
	if match_3_ascii(s, pos, `T`, `u`, `e`) {
		return 2
	}
	if match_3_ascii(s, pos, `W`, `e`, `d`) {
		return 3
	}
	if match_3_ascii(s, pos, `T`, `h`, `u`) {
		return 4
	}
	if match_3_ascii(s, pos, `F`, `r`, `i`) {
		return 5
	}
	if match_3_ascii(s, pos, `S`, `a`, `t`) {
		return 6
	}
	return -1
}

fn parse_imf_month(s string, pos int) int {
	if match_3_ascii(s, pos, `J`, `a`, `n`) {
		return 1
	}
	if match_3_ascii(s, pos, `F`, `e`, `b`) {
		return 2
	}
	if match_3_ascii(s, pos, `M`, `a`, `r`) {
		return 3
	}
	if match_3_ascii(s, pos, `A`, `p`, `r`) {
		return 4
	}
	if match_3_ascii(s, pos, `M`, `a`, `y`) {
		return 5
	}
	if match_3_ascii(s, pos, `J`, `u`, `n`) {
		return 6
	}
	if match_3_ascii(s, pos, `J`, `u`, `l`) {
		return 7
	}
	if match_3_ascii(s, pos, `A`, `u`, `g`) {
		return 8
	}
	if match_3_ascii(s, pos, `S`, `e`, `p`) {
		return 9
	}
	if match_3_ascii(s, pos, `O`, `c`, `t`) {
		return 10
	}
	if match_3_ascii(s, pos, `N`, `o`, `v`) {
		return 11
	}
	if match_3_ascii(s, pos, `D`, `e`, `c`) {
		return 12
	}
	return -1
}

// parse_retry_after_ns strictly parses an RFC 9110 Retry-After header value,
// supporting both non-negative delta-seconds and IMF-fixdate HTTP-date
// (e.g. "Sun, 06 Nov 1994 08:49:37 GMT") relative to now_utc_sec.
// Zero heap allocations; rejects malformed values and nanosecond overflow.
pub fn parse_retry_after_ns(header string, now_utc_sec i64) !u64 {
	mut lo := 0
	mut hi := header.len
	for lo < hi && (header[lo] == ` ` || header[lo] == `\t`) {
		lo++
	}
	for hi > lo && (header[hi - 1] == ` ` || header[hi - 1] == `\t`) {
		hi--
	}
	n := hi - lo
	if n == 0 {
		return errors.new_literal(err_invalid_retry_after, .invalid_input, 'empty Retry-After header')
	}

	// Case 1: delay-seconds (1*DIGIT)
	if header[lo] >= `0` && header[lo] <= `9` {
		mut secs := u64(0)
		mut overflow := false
		for i := lo; i < hi; i++ {
			b := header[i]
			if b < `0` || b > `9` {
				return errors.new_literal(err_invalid_retry_after, .invalid_input, 'invalid digit in Retry-After delta-seconds')
			}
			if !overflow {
				d := u64(b - `0`)
				if secs > (max_retry_after_secs - d) / 10 {
					overflow = true
				} else {
					secs = secs * 10 + d
				}
			}
		}
		if overflow {
			return errors.new_literal(err_invalid_retry_after, .limit_exceeded, 'Retry-After delta-seconds overflows u64 nanoseconds')
		}
		return secs * ns_per_sec
	}

	// Case 2: RFC 9110 IMF-fixdate ("Sun, 06 Nov 1994 08:49:37 GMT", exact length 29)
	if n != 29 {
		return errors.new_literal(err_invalid_retry_after, .invalid_input, 'invalid Retry-After HTTP-date length')
	}
	if header[lo + 3] != `,` || header[lo + 4] != ` ` || header[lo + 7] != ` `
		|| header[lo + 11] != ` ` || header[lo + 16] != ` ` || header[lo + 19] != `:`
		|| header[lo + 22] != `:` || header[lo + 25] != ` `
		|| !match_3_ascii(header, lo + 26, `G`, `M`, `T`) {
		return errors.new_literal(err_invalid_retry_after, .invalid_input, 'invalid Retry-After IMF-fixdate syntax')
	}
	wday := parse_imf_weekday(header, lo)
	day := parse_2_ascii_digits(header, lo + 5)
	month := parse_imf_month(header, lo + 8)
	year := parse_4_ascii_digits(header, lo + 12)
	hour := parse_2_ascii_digits(header, lo + 17)
	minute := parse_2_ascii_digits(header, lo + 20)
	second := parse_2_ascii_digits(header, lo + 23)
	if wday < 0 || month < 1 || year < 0 || day < 1 || day > days_in_month_greg(year, month)
		|| hour < 0 || hour > 23 || minute < 0 || minute > 59 || second < 0 || second > 59 {
		return errors.new_literal(err_invalid_retry_after, .invalid_input, 'invalid Retry-After IMF-fixdate components')
	}
	days := days_from_civil_greg(i64(year), i64(month), i64(day))
	// 1970-01-01 (days == 0) was Thursday (4).
	mut calc_wday := int((days + 4) % 7)
	if calc_wday < 0 {
		calc_wday += 7
	}
	if calc_wday != wday {
		return errors.new_literal(err_invalid_retry_after, .invalid_input, 'Retry-After IMF-fixdate weekday mismatch')
	}
	target_sec := days * 86400 + i64(hour) * 3600 + i64(minute) * 60 + i64(second)
	if target_sec <= now_utc_sec {
		return u64(0)
	}
	// target_sec > now_utc_sec: compute unsigned difference safely even across negative now_utc_sec.
	delta_sec := u64(target_sec) - u64(now_utc_sec)
	if delta_sec > max_retry_after_secs {
		return errors.new_literal(err_invalid_retry_after, .limit_exceeded, 'Retry-After HTTP-date delta overflows u64 nanoseconds')
	}
	return delta_sec * ns_per_sec
}

enum SendDisposition {
	ok_200
	corrupt_200
	permanent_reject
	non_retryable_unknown
	retryable_reject
	retryable_unknown
}

struct SendOutcome {
	disp        SendDisposition
	sent_count  u64
	rej_count   u64
	retry_delay u64
}

enum WaitOutcome {
	ready
	deferred_clock
	deferred_deadline
}

fn map_ctx_cause_err(cause int) IError {
	if cause == bctx.err_deadline_exceeded {
		return errors.new_literal(err_deadline_exceeded, .timeout, 'context deadline exceeded')
	}
	return errors.new_literal(err_canceled, .canceled, 'context canceled')
}

fn read_wall_utc_sec(st &ExporterState) i64 {
	if st.clock.is_valid() {
		if ts := st.clock.now_wall() {
			return ts.unix_seconds()
		} else {
			errors.destroy_error(err)
		}
	}
	return bclock.now_utc().unix_seconds()
}

fn compute_retry_delay_ns(mut st ExporterState, attempt int, retry_after string, clk bctx.MonotonicClockRef) u64 {
	max_ra_ns := u64(st.max_retry_after_ms) * u64(1_000_000)
	if retry_after != '' && !is_blank_ascii(retry_after) {
		now_sec := read_wall_utc_sec(st)
		if parsed := parse_retry_after_ns(retry_after, now_sec) {
			return if parsed > max_ra_ns { max_ra_ns } else { parsed }
		} else {
			is_overflow := errors.category_of(err) == .limit_exceeded
			errors.destroy_error(err)
			if is_overflow {
				return max_ra_ns
			}
		}
	}
	policy := resilience.RetryPolicy{
		max_attempts:  st.limits.max_attempts
		base_delay_ns: u64(st.retry_base_ms) * u64(1_000_000)
		max_delay_ns:  u64(st.retry_max_ms) * u64(1_000_000)
		backoff:       .exponential
		jitter:        .equal
		seed:          st.jitter_seed
		idempotency:   .idempotent_only
		clock:         clk
		poll_step:     time.millisecond
	}
	delay, next_rng := resilience.compute_backoff_ns(policy, attempt, st.rng_state) or {
		errors.destroy_error(err)
		return u64(st.retry_base_ms) * u64(1_000_000)
	}
	st.rng_state = next_rng
	return delay
}

fn classify_reply(mut st ExporterState, reply HttpReply, batch_count u64, attempt int, clk bctx.MonotonicClockRef) SendOutcome {
	if reply.status_code < 100 || reply.status_code > 599 {
		return SendOutcome{
			disp: .non_retryable_unknown
		}
	}
	if reply.status_code == 200 {
		if !is_valid_protobuf_content_type(reply.content_type) {
			return SendOutcome{
				disp: .corrupt_200
			}
		}
		if reply.body_len < 0 || reply.body_len > st.reply_buf.len {
			return SendOutcome{
				disp: .corrupt_200
			}
		}
		// raw_body_bytes == 0 means complete raw reply equals body_len; any positive
		// mismatch (truncation or raw cap breach) fails closed as corrupt_200 (0 retries).
		if reply.raw_body_bytes > 0
			&& (reply.raw_body_bytes > st.max_reply_raw_bytes || reply.raw_body_bytes != u64(reply.body_len)) {
			return SendOutcome{
				disp: .corrupt_200
			}
		}
		raw_slice := unsafe { st.reply_buf[..reply.body_len] }
		rej_i64 := decode_reply_rejected_count(raw_slice, reply.content_encoding, st.max_reply_raw_bytes,
			st.limits.max_reply_bytes, st.max_reply_expansion_ratio) or {
			errors.destroy_error(err)
			return SendOutcome{
				disp: .corrupt_200
			}
		}
		if rej_i64 < 0 || u64(rej_i64) > batch_count {
			return SendOutcome{
				disp: .corrupt_200
			}
		}
		rej_u64 := u64(rej_i64)
		return SendOutcome{
			disp:       .ok_200
			sent_count: batch_count - rej_u64
			rej_count:  rej_u64
		}
	}
	if reply.status_code == 429 || reply.status_code == 503 {
		delay := compute_retry_delay_ns(mut st, attempt, reply.retry_after, clk)
		return SendOutcome{
			disp:        .retryable_reject
			retry_delay: delay
		}
	}
	if reply.status_code == 502 || reply.status_code == 504 {
		delay := compute_retry_delay_ns(mut st, attempt, reply.retry_after, clk)
		return SendOutcome{
			disp:        .retryable_unknown
			retry_delay: delay
		}
	}
	if (reply.status_code >= 400 && reply.status_code < 500) || reply.status_code == 501 {
		return SendOutcome{
			disp: .permanent_reject
		}
	}
	return SendOutcome{
		disp: .non_retryable_unknown
	}
}

// wait_for_retry_delay waits until retry_delay_ns has elapsed since parked_at_ns
// without holding st.mtx (overflow-free across the entire u64 monotonic domain).
// Enforces Adv-M5: if remaining delay exceeds ctx.remaining(), returns
// .deferred_deadline immediately without sleeping or retrying prematurely.
fn wait_for_retry_delay(mut st ExporterState, mut ctx bctx.Context, parked_at_ns u64, retry_delay_ns u64) WaitOutcome {
	if ctx.cause_code() != 0 {
		return .deferred_deadline
	}
	clk := ctx.clock_source()
	initial_rem := remaining_retry_delay_ns(parked_at_ns, retry_delay_ns, clk.now_ns())
	if rem := ctx.remaining() {
		if rem <= 0 || initial_rem > u64(rem) {
			return .deferred_deadline
		}
	}
	if initial_rem == 0 {
		return .ready
	}
	if st.sleep_fn != unsafe { nil } {
		st.sleep_fn(st.sleep_data, initial_rem, mut ctx) or {
			errors.destroy_error(err)
			return .deferred_deadline
		}
		if ctx.cause_code() != 0 {
			return .deferred_deadline
		}
		st.mtx.lock()
		closed := st.closed
		st.mtx.unlock()
		if closed || remaining_retry_delay_ns(parked_at_ns, retry_delay_ns, clk.now_ns()) > 0 {
			return .deferred_deadline
		}
		return .ready
	}
	// Non-system virtual clock without an injected sleep_fn cannot self-advance;
	// defer this signal cleanly so the caller can advance the virtual clock.
	if clk.domain_id() != 0 {
		return .deferred_clock
	}
	// OS monotonic clock cooperative sleep loop (no lock held).
	for {
		if ctx.cause_code() != 0 {
			return .deferred_deadline
		}
		st.mtx.lock()
		closed := st.closed
		st.mtx.unlock()
		if closed {
			return .deferred_deadline
		}
		rem_wait := remaining_retry_delay_ns(parked_at_ns, retry_delay_ns, clk.now_ns())
		if rem_wait == 0 {
			return .ready
		}
		if rem := ctx.remaining() {
			if rem <= 0 || rem_wait > u64(rem) {
				return .deferred_deadline
			}
		}
		max_slice := u64(10 * time.millisecond)
		mut slice := if rem_wait < max_slice { rem_wait } else { max_slice }
		if slice > u64(max_i64) {
			slice = u64(max_i64)
		}
		time.sleep(time.Duration(i64(slice)))
	}
	return .deferred_deadline
}

fn pop_fresh_batch_locked(mut st ExporterState, sig SignalKind) PendingBatch {
	mut q := if sig == .traces { &st.trace_q } else { &st.log_q }
	if q.is_empty() {
		return PendingBatch{}
	}
	first_scope := clone_str_safe(q.peek_scope())
	// Count how many records fit in this batch before allocating the batch slice.
	mut fit_count := 0
	mut field_sum := u64(0)
	for i := 0; i < q.count; i++ {
		idx := (q.head + i) % q.items.len
		item := q.items[idx]
		if item.scope_name != first_scope {
			break
		}
		flen := len_delimited_field_len(2, u64(item.payload.len)) or {
			errors.destroy_error(err)
			break
		}
		next_sum := checked_add_u64(field_sum, flen) or {
			errors.destroy_error(err)
			break
		}
		wire_size := calc_batch_request_size(u64(st.resource_wire.len), first_scope, st.scope_version,
			next_sum) or {
			errors.destroy_error(err)
			break
		}
		if wire_size > st.limits.max_batch_bytes {
			break
		}
		field_sum = next_sum
		fit_count++
	}
	if fit_count == 0 {
		// Safety fallback (single record was already verified <= max_batch_bytes on enqueue).
		fit_count = 1
	}
	mut recs := []QueuedRecord{cap: fit_count}
	mut reserved := u64(0)
	for _ in 0 .. fit_count {
		r := q.pop()
		reserved += r.reserved_bytes
		recs << r
	}
	st.queued_bytes -= reserved
	st.inflight_bytes += reserved
	st.inflight_records += u64(fit_count)
	return PendingBatch{
		active:         true
		signal:         sig
		scope_name:     first_scope
		records:        recs
		reserved_bytes: reserved
		attempts:       0
		parked_at_ns:   0
		retry_delay_ns: 0
	}
}

fn take_retry_batch_locked(mut st ExporterState, sig SignalKind) PendingBatch {
	mut batch := PendingBatch{}
	if sig == .traces {
		batch = st.trace_retry
		st.trace_retry = PendingBatch{}
	} else {
		batch = st.log_retry
		st.log_retry = PendingBatch{}
	}
	st.retry_bytes -= batch.reserved_bytes
	st.inflight_bytes += batch.reserved_bytes
	st.inflight_records += u64(batch.records.len)
	return batch
}

fn park_retry_batch_locked(mut st ExporterState, batch PendingBatch) {
	st.active_retry_records -= u64(batch.records.len)
	if batch.signal == .traces {
		st.trace_retry = batch
	} else {
		st.log_retry = batch
	}
}

fn execute_single_attempt(mut st ExporterState, batch &PendingBatch, mut ctx bctx.Context) SendOutcome {
	clk := ctx.clock_source()
	path := if batch.signal == .traces { st.traces_path } else { st.logs_path }
	mut body := encode_batch_request(st.resource_wire, batch.scope_name, st.scope_version,
		batch.records) or {
		errors.destroy_error(err)
		return SendOutcome{
			disp: .non_retryable_unknown
		}
	}
	defer {
		if body.cap > 0 {
			unsafe { body.free() }
		}
	}
	req := RequestView{
		method:       'POST'
		path:         path
		content_type: protobuf_content_type
		body:         body
	}
	// Mutex is NOT held while invoking caller-injected transport!
	reply := st.transport.send_fn(st.transport.user_data, req, mut st.reply_buf, mut ctx) or {
		errors.destroy_error(err)
		delay := compute_retry_delay_ns(mut st, batch.attempts + 1, '', clk)
		return SendOutcome{
			disp:        .retryable_unknown
			retry_delay: delay
		}
	}
	return classify_reply(mut st, reply, u64(batch.records.len), batch.attempts + 1, clk)
}

fn compute_fresh_min_retry_delay(st &ExporterState, clk bctx.MonotonicClockRef) u64 {
	mut s := unsafe { &ExporterState(st) }
	dom := clk.domain_id()
	now_ns := clk.now_ns()
	mut found := false
	mut best := u64(0)
	s.mtx.lock()
	if s.trace_retry.active && s.trace_retry.clock_domain_id == dom {
		rem := remaining_retry_delay_ns(s.trace_retry.parked_at_ns, s.trace_retry.retry_delay_ns,
			now_ns)
		best = rem
		found = true
	}
	if s.log_retry.active && s.log_retry.clock_domain_id == dom {
		rem := remaining_retry_delay_ns(s.log_retry.parked_at_ns, s.log_retry.retry_delay_ns,
			now_ns)
		if !found || rem < best {
			best = rem
			found = true
		}
	}
	s.mtx.unlock()
	return if found { best } else { u64(0) }
}

// drain sends queued OTLP trace and log batches via TransportRef until both
// queues are empty, ctx expires/cancels, or a retry delay exceeds remaining ctx
// deadline (stopping immediately without premature retry).
// Enforces a single active drainer (concurrent drain fails with err_drainer_busy)
// and never holds internal locks across TransportRef.send_fn or retry sleeps.
pub fn (mut e Exporter) drain(mut ctx bctx.Context) !ExportReport {
	if e.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized exporter')
	}
	if !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'uninitialized context')
	}
	mut st := e.state
	self_tid := sync.thread_id()

	st.mtx.lock()
	if st.closed {
		st.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'exporter is closed')
	}
	if st.drainer_active {
		st.mtx.unlock()
		return errors.new_literal(err_drainer_busy, .conflict, 'exporter drain already in progress')
	}
	st.drainer_active = true
	st.drainer_tid = self_tid
	st.mtx.unlock()

	defer {
		st.mtx.lock()
		st.drainer_active = false
		st.drainer_tid = 0
		should_destroy := st.destroy_pending
		st.mtx.unlock()
		if should_destroy {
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
	}

	cause0 := ctx.cause_code()
	if cause0 != 0 {
		return map_ctx_cause_err(cause0)
	}

	clk := ctx.clock_source()
	clk_dom := clk.domain_id()

	// Validate clock domain compatibility with any parked retry batches before draining.
	st.mtx.lock()
	domain_mismatch := (st.trace_retry.active && st.trace_retry.clock_domain_id != clk_dom)
		|| (st.log_retry.active && st.log_retry.clock_domain_id != clk_dom)
	st.mtx.unlock()
	if domain_mismatch {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'context clock domain does not match parked retry schedule')
	}

	// Lazily allocate single-drainer reusable reply buffer.
	if st.reply_buf.len == 0 {
		st.reply_buf = []u8{len: int(st.max_reply_raw_bytes)}
	}

	mut next_sig := SignalKind.traces
	mut trace_done := false
	mut log_done := false
	mut retry_deferred := false
	mut stop_drain := false

	for !(trace_done && log_done) && !stop_drain {
		if ctx.cause_code() != 0 {
			break
		}
		st.mtx.lock()
		closed_now := st.closed
		st.mtx.unlock()
		if closed_now {
			break
		}

		sig := if next_sig == .traces {
			if !trace_done { SignalKind.traces } else { SignalKind.logs }
		} else {
			if !log_done { SignalKind.logs } else { SignalKind.traces }
		}
		next_sig = if sig == .traces { SignalKind.logs } else { SignalKind.traces }

		// Acquire next batch (pending retry batch first, else fresh FIFO batch).
		st.mtx.lock()
		has_retry := if sig == .traces { st.trace_retry.active } else { st.log_retry.active }
		retry_parked_at := if sig == .traces {
			st.trace_retry.parked_at_ns
		} else {
			st.log_retry.parked_at_ns
		}
		retry_delay := if sig == .traces {
			st.trace_retry.retry_delay_ns
		} else {
			st.log_retry.retry_delay_ns
		}
		mut batch := PendingBatch{}
		if !has_retry {
			batch = pop_fresh_batch_locked(mut st, sig)
		}
		st.mtx.unlock()

		if has_retry {
			rem_wait := remaining_retry_delay_ns(retry_parked_at, retry_delay, clk.now_ns())
			if rem_wait > 0 {
				wres := wait_for_retry_delay(mut st, mut ctx, retry_parked_at, retry_delay)
				if wres != .ready {
					retry_deferred = true
					if wres == .deferred_deadline {
						stop_drain = true
						break
					}
					if sig == .traces {
						trace_done = true
					} else {
						log_done = true
					}
					continue
				}
			}
			st.mtx.lock()
			if st.closed {
				st.mtx.unlock()
				break
			}
			batch = take_retry_batch_locked(mut st, sig)
			st.mtx.unlock()
		}

		if !batch.active {
			if sig == .traces {
				trace_done = true
			} else {
				log_done = true
			}
			continue
		}

		// Deliver batch with bounded retry loop (mutex NOT held during I/O or sleep).
		for {
			outcome := execute_single_attempt(mut st, &batch, mut ctx)
			batch.attempts++
			rec_count := u64(batch.records.len)
			is_retryable := outcome.disp == .retryable_reject || outcome.disp == .retryable_unknown

			if !is_retryable || batch.attempts >= st.limits.max_attempts {
				batch_reserved := batch.reserved_bytes
				// Reclaim heap storage BEFORE releasing inflight_bytes so new
				// reservations never overlap with previous batch allocations.
				batch.destroy()
				st.mtx.lock()
				st.attempts++
				st.inflight_bytes -= batch_reserved
				st.inflight_records -= rec_count
				match outcome.disp {
					.ok_200 {
						st.sent += outcome.sent_count
						st.rejected += outcome.rej_count
					}
					.corrupt_200, .non_retryable_unknown, .retryable_unknown {
						st.unknown_outcome += rec_count
					}
					.permanent_reject, .retryable_reject {
						st.rejected += rec_count
					}
				}
				st.mtx.unlock()
				break
			}

			// Retryable failure with remaining attempt budget.
			now_after := clk.now_ns()
			batch.parked_at_ns = now_after
			batch.retry_delay_ns = outcome.retry_delay
			batch.clock_domain_id = clk_dom

			// Transition inflight -> retry BEFORE waiting so accounting stays exact.
			st.mtx.lock()
			st.attempts++
			st.inflight_bytes -= batch.reserved_bytes
			st.retry_bytes += batch.reserved_bytes
			st.inflight_records -= rec_count
			st.active_retry_records += rec_count
			closed_mid := st.closed
			st.mtx.unlock()

			if closed_mid {
				st.mtx.lock()
				park_retry_batch_locked(mut st, batch)
				st.mtx.unlock()
				stop_drain = true
				break
			}

			wres := wait_for_retry_delay(mut st, mut ctx, now_after, outcome.retry_delay)
			if wres != .ready {
				st.mtx.lock()
				park_retry_batch_locked(mut st, batch)
				st.mtx.unlock()
				retry_deferred = true
				if wres == .deferred_deadline {
					stop_drain = true
					break
				}
				if sig == .traces {
					trace_done = true
				} else {
					log_done = true
				}
				break
			}

			// Wait succeeded; transition retry -> inflight for next attempt.
			st.mtx.lock()
			if st.closed {
				park_retry_batch_locked(mut st, batch)
				st.mtx.unlock()
				stop_drain = true
				break
			}
			st.retry_bytes -= batch.reserved_bytes
			st.inflight_bytes += batch.reserved_bytes
			st.active_retry_records -= rec_count
			st.inflight_records += rec_count
			st.mtx.unlock()
		}
	}

	fresh_delay := if retry_deferred {
		compute_fresh_min_retry_delay(st, clk)
	} else {
		u64(0)
	}
	return snapshot_report(st, retry_deferred, fresh_delay)
}
