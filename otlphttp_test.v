module otlphttp

import base.clock as bclock
import base.context as bctx
import base.errors
import codec
import codec.compress
import math
import observe
import observe.logs
import observe.traces
import sync
import time

struct CapturedReq {
mut:
	path         string
	content_type string
	body         []u8
}

fn (mut c CapturedReq) destroy() {
	if c.path != '' {
		unsafe { c.path.free() }
	}
	if c.content_type != '' {
		unsafe { c.content_type.free() }
	}
	if c.body.cap > 0 {
		unsafe { c.body.free() }
	}
	c.path = ''
	c.content_type = ''
	c.body = []u8{}
}

struct MockTransport {
mut:
	mtx               &sync.Mutex = unsafe { nil }
	calls             int
	status_seq        []int
	retry_after_seq   []string
	reply_body        []u8
	content_encoding  string
	raw_body_override u64
	fail_transport    bool
	fail_first_n      int
	captured          []CapturedReq
	capture_limit     int
}

fn new_mock_transport(capture_limit int) MockTransport {
	return MockTransport{
		mtx:           sync.new_mutex()
		captured:      []CapturedReq{cap: capture_limit}
		capture_limit: capture_limit
	}
}

fn (mut m MockTransport) destroy() {
	for i := 0; i < m.captured.len; i++ {
		m.captured[i].destroy()
	}
	if m.captured.cap > 0 {
		unsafe { m.captured.free() }
	}
	if m.status_seq.cap > 0 {
		unsafe { m.status_seq.free() }
	}
	if m.retry_after_seq.cap > 0 {
		unsafe { (&array(&m.retry_after_seq)).free() }
	}
	if m.reply_body.cap > 0 {
		unsafe { m.reply_body.free() }
	}
	if m.mtx != unsafe { nil } {
		m.mtx.destroy()
		unsafe { free(m.mtx) }
		m.mtx = unsafe { nil }
	}
}

fn mock_send_cb(user_data voidptr, req RequestView, mut reply_buf []u8, mut _ bctx.Context) !HttpReply {
	mut m := unsafe { &MockTransport(user_data) }
	m.mtx.lock()
	idx := m.calls
	m.calls++
	if m.captured.len < m.capture_limit {
		mut body_copy := []u8{len: req.body.len}
		if req.body.len > 0 {
			unsafe { vmemcpy(body_copy.data, req.body.data, req.body.len) }
		}
		m.captured << CapturedReq{
			path:         req.path.clone()
			content_type: req.content_type.clone()
			body:         body_copy
		}
	}
	should_fail := m.fail_transport || idx < m.fail_first_n
	status := if idx < m.status_seq.len {
		m.status_seq[idx]
	} else if m.status_seq.len > 0 {
		m.status_seq[m.status_seq.len - 1]
	} else {
		200
	}
	ra := if idx < m.retry_after_seq.len { m.retry_after_seq[idx] } else { '' }
	enc := m.content_encoding
	raw_ovr := m.raw_body_override
	mut copy_len := 0
	if status == 200 && m.reply_body.len > 0 {
		copy_len = if m.reply_body.len <= reply_buf.len { m.reply_body.len } else { reply_buf.len }
		if copy_len > 0 {
			unsafe { vmemcpy(reply_buf.data, m.reply_body.data, copy_len) }
		}
	}
	m.mtx.unlock()
	if should_fail {
		return errors.new_literal(err_transport_failed, .unavailable, 'mock transport failure')
	}
	return HttpReply{
		status_code:      status
		content_type:     protobuf_content_type
		content_encoding: enc
		retry_after:      ra
		body_len:         copy_len
		raw_body_bytes:   raw_ovr
	}
}

struct VirtualSleepRecorder {
mut:
	mc       &bclock.ManualClock = unsafe { nil }
	delays   []u64
	max_recs int
}

fn new_sleep_recorder(mut mc bclock.ManualClock, max_recs int) VirtualSleepRecorder {
	return VirtualSleepRecorder{
		mc:       &mc
		delays:   []u64{cap: max_recs}
		max_recs: max_recs
	}
}

fn (mut r VirtualSleepRecorder) destroy() {
	if r.delays.cap > 0 {
		unsafe { r.delays.free() }
	}
	r.delays = []u64{}
}

fn virtual_sleep_cb(user_data voidptr, delay_ns u64, mut _ bctx.Context) ! {
	mut r := unsafe { &VirtualSleepRecorder(user_data) }
	if r.delays.len < r.max_recs {
		r.delays << delay_ns
	}
	r.mc.advance(time.Duration(i64(delay_ns)))!
}

fn make_test_span(name string, scope string, start_sec i64, end_sec i64, tid_last u8, sid_last u8, attrs []observe.AttrView) traces.SpanView {
	mut raw_tid := [16]u8{}
	raw_tid[0] = 0x4b
	raw_tid[15] = tid_last
	mut raw_sid := [8]u8{}
	raw_sid[0] = 0x0f
	raw_sid[7] = sid_last
	tid := observe.trace_id_from_bytes(raw_tid) or { panic(err) }
	sid := observe.span_id_from_bytes(raw_sid) or { panic(err) }
	tc := observe.new_trace_context(tid, sid, observe.trace_flags(0x01), false) or { panic(err) }
	st := bclock.new_timestamp(start_sec, 123_000, 0, .utc_z, 9, .manual) or { panic(err) }
	et := bclock.new_timestamp(end_sec, 456_000, 0, .utc_z, 9, .manual) or { panic(err) }
	return traces.SpanView{
		scope_name:         scope
		name:               name
		kind:               .server
		trace_ctx:          tc
		start_time:         st
		end_time:           et
		duration_ns:        u64(end_sec - start_sec) * 1_000_000_000 + 333_000
		status:             .ok
		status_description: ''
		attrs:              attrs
	}
}

fn make_test_log(msg string, target string, sec i64, level logs.Level, attrs []observe.AttrView) logs.LogRecordView {
	ts := bclock.new_timestamp(sec, 789_000, 0, .utc_z, 9, .manual) or { panic(err) }
	return logs.LogRecordView{
		timestamp: ts
		level:     level
		target:    target
		message:   msg
		attrs:     attrs
	}
}

fn encode_partial_success_reply(rejected i64, err_msg string) []u8 {
	mut inner := []u8{len: 64 + err_msg.len}
	mut wi := codec.new_writer_into(mut inner, .little, make_codec_limits(u64(inner.len))) or {
		panic(err)
	}
	if rejected != 0 {
		write_varint_field(mut wi, 1, u64(rejected)) or { panic(err) }
	}
	if err_msg != '' {
		write_string_field(mut wi, 2, err_msg) or { panic(err) }
	}
	inner_len := wi.written_len()
	mut outer := []u8{len: 16 + inner_len}
	mut wo := codec.new_writer_into(mut outer, .little, make_codec_limits(u64(outer.len))) or {
		panic(err)
	}
	write_bytes_field(mut wo, 1, inner[..inner_len]) or { panic(err) }
	out_len := wo.written_len()
	mut exact := []u8{len: out_len}
	unsafe {
		vmemcpy(exact.data, outer.data, out_len)
		inner.free()
		outer.free()
	}
	return exact
}

fn bytes_contain_ascii(haystack []u8, needle string) bool {
	if needle == '' || needle.len > haystack.len {
		return false
	}
	limit := haystack.len - needle.len
	for i := 0; i <= limit; i++ {
		mut matched := true
		for j := 0; j < needle.len; j++ {
			if haystack[i + j] != needle[j] {
				matched = false
				break
			}
		}
		if matched {
			return true
		}
	}
	return false
}

fn bytes_contain_slice(haystack []u8, needle []u8) bool {
	if needle.len == 0 || needle.len > haystack.len {
		return false
	}
	limit := haystack.len - needle.len
	for i := 0; i <= limit; i++ {
		mut matched := true
		for j := 0; j < needle.len; j++ {
			if haystack[i + j] != needle[j] {
				matched = false
				break
			}
		}
		if matched {
			return true
		}
	}
	return false
}

fn test_config_and_zero_value_fail_closed() {
	mut zero_exp := Exporter{}
	assert zero_exp.is_closed()
	if _ := zero_exp.span_sink() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := zero_exp.log_sink() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	mut bg := bctx.background()
	if _ := zero_exp.drain(mut bg) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zero_exp.close()
	zero_exp.destroy()

	mut mt := new_mock_transport(2)
	defer {
		mt.destroy()
	}
	tref := TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt
	}

	// Zero limits rejected
	if mut e := new_exporter(Limits{}, tref) {
		e.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Nil send_fn rejected
	valid_l := Limits{
		max_queue_bytes: 8192
		max_batch_bytes: 4096
		max_reply_bytes: 1024
		max_attempts:    3
	}
	if mut e := new_exporter(valid_l, TransportRef{}) {
		e.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// max_batch_bytes > max_queue_bytes rejected
	if mut e := new_exporter(Limits{
		max_queue_bytes: 1024
		max_batch_bytes: 2048
		max_reply_bytes: 512
		max_attempts:    1
	}, tref) {
		e.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// new_exporter_with_config requires explicit service_name or resource_attrs
	if mut e := new_exporter_with_config(Config{
		limits: valid_l
	}, tref) {
		e.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Invalid path rejected
	if mut e := new_exporter_with_config(Config{
		limits:       valid_l
		service_name: 'svc'
		traces_path:  'v1/traces'
	}, tref) {
		e.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Duplicate service.name rejected
	mut dup_attrs := [ResourceAttr{
		key:   'service.name'
		value: 'other'
	}]
	defer {
		unsafe { dup_attrs.free() }
	}
	if mut e := new_exporter_with_config(Config{
		limits:         valid_l
		service_name:   'svc'
		resource_attrs: dup_attrs
	}, tref) {
		e.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Negative / inverted retry backoff rejected
	if mut e := new_exporter_with_config(Config{
		limits:        valid_l
		service_name:  'svc'
		retry_base_ms: 500
		retry_max_ms:  100
	}, tref) {
		e.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

fn test_convenience_constructor_and_non_blocking_sinks() {
	mut mt := new_mock_transport(4)
	defer {
		mt.destroy()
	}
	mut exp := new_exporter(Limits{
		max_queue_bytes: 4096
		max_batch_bytes: 2048
		max_reply_bytes: 1024
		max_attempts:    2
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt
	}) or { panic(err) }
	defer {
		exp.destroy()
	}

	ss := exp.span_sink() or { panic(err) }
	ls := exp.log_sink() or { panic(err) }
	ss.write(make_test_span('op1', 'svc.traces', 1_700_000_000, 1_700_000_001, 1, 1, []observe.AttrView{})) or {
		panic(err)
	}
	ls.write(make_test_log('hello', 'svc.logs', 1_700_000_000, .info, []observe.AttrView{})) or {
		panic(err)
	}
	ss.flush() or { panic(err) }
	ls.flush() or { panic(err) }

	// Producers must NEVER trigger network I/O before drain().
	assert mt.calls == 0
	r_before := exp.report()
	assert r_before.pending_records == 2
	assert r_before.pending_bytes > 0
	assert r_before.reserved_bytes == r_before.queued_bytes

	mut ctx := bctx.background()
	rep := exp.drain(mut ctx) or { panic(err) }
	assert rep.sent == 2
	assert rep.rejected == 0
	assert rep.dropped_local == 0
	assert rep.pending_bytes == 0
	assert rep.reserved_bytes == 0
	assert mt.calls == 2
	assert mt.captured[0].path == '/v1/traces'
	assert mt.captured[0].content_type == 'application/x-protobuf'
	assert mt.captured[1].path == '/v1/logs'
	assert mt.captured[1].content_type == 'application/x-protobuf'
}

fn test_oversized_record_rejected_and_full_queue_drops_newest() {
	mut mt := new_mock_transport(4)
	defer {
		mt.destroy()
	}
	mut exp := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 320
			max_batch_bytes: 256
			max_reply_bytes: 512
			max_attempts:    1
		}
		service_name: 'tiny'
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt
	}) or { panic(err) }
	defer {
		exp.destroy()
	}

	ls := exp.log_sink() or { panic(err) }

	// Oversized single log (> max_batch_bytes = 256) rejected explicitly.
	mut big_bytes := []u8{len: 300, init: `A`}
	big_msg := unsafe { tos(big_bytes.data, big_bytes.len) }
	if _ := ls.write(make_test_log(big_msg, 't', 1_700_000_000, .info, []observe.AttrView{})) {
		unsafe { big_bytes.free() }
		assert false
	} else {
		assert errors.code_of(err) == err_record_too_large
		errors.destroy_error(err)
	}
	unsafe { big_bytes.free() }
	assert exp.report().rejected == 1
	assert exp.report().reserved_bytes == 0

	// Invalid record (NaN float attribute) rejected with err_invalid_record.
	mut bad_attrs := [observe.attr_float('nan', math.nan())]
	defer {
		unsafe { bad_attrs.free() }
	}
	if _ := ls.write(make_test_log('x', 't', 1_700_000_000, .info, bad_attrs)) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_record
		errors.destroy_error(err)
	}

	// Fill queue until full; newest records drop locally with err_queue_full.
	mut accepted := u64(0)
	mut dropped := u64(0)
	for i := 0; i < 30; i++ {
		if _ := ls.write(make_test_log('payload-0123456789-abcdef', 't', 1_700_000_000 + i,
			.info, []observe.AttrView{}))
		{
			accepted++
		} else {
			assert errors.code_of(err) == err_queue_full
			errors.destroy_error(err)
			dropped++
		}
		assert exp.report().reserved_bytes <= 320
	}
	assert accepted > 0
	assert dropped > 0
	assert exp.report().dropped_local == dropped

	mut ctx := bctx.background()
	rep := exp.drain(mut ctx) or { panic(err) }
	assert rep.sent == accepted
	assert rep.dropped_local == dropped
	assert rep.rejected == 1
	assert rep.pending_bytes == 0
	assert rep.reserved_bytes == 0
}

fn test_200_partial_success_records_rejected_with_zero_retries() {
	mut mt := new_mock_transport(4)
	defer {
		mt.destroy()
	}
	mt.reply_body = encode_partial_success_reply(3, '3 spans invalid')

	mut exp := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 16384
			max_batch_bytes: 8192
			max_reply_bytes: 1024
			max_attempts:    5
		}
		service_name: 'orders'
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt
	}) or { panic(err) }
	defer {
		exp.destroy()
	}

	ss := exp.span_sink() or { panic(err) }
	for i := 0; i < 5; i++ {
		ss.write(make_test_span('span', 'orders', 1_700_000_000, 1_700_000_001, u8(i + 1),
			u8(i + 1), []observe.AttrView{})) or { panic(err) }
	}
	mut ctx := bctx.background()
	rep := exp.drain(mut ctx) or { panic(err) }
	assert mt.calls == 1 // ZERO retries on 200 partial_success!
	assert rep.sent == 2
	assert rep.rejected == 3
	assert rep.unknown_outcome == 0
	assert rep.pending_bytes == 0
}

fn test_200_gzip_partial_success_and_decompression_bomb_protection() {
	// 1. Valid gzip-compressed partial_success reply (rejected = 2 of 4 logs).
	raw_ps := encode_partial_success_reply(2, 'two logs dropped')
	defer {
		unsafe { raw_ps.free() }
	}
	comp_limits := compress.Limits{
		max_input_bytes:       4096
		max_output_bytes:      4096
		max_expansion_ratio:   100
		min_ratio_check_bytes: 4096
		max_memory_bytes:      8192
		max_dictionary_bytes:  1
	}
	mut gz_ps := compress.encode(raw_ps, .gzip, .balanced, comp_limits) or { panic(err) }
	defer {
		gz_ps.destroy()
	}

	mut mt1 := new_mock_transport(2)
	defer {
		mt1.destroy()
	}
	mt1.content_encoding = 'gzip'
	mt1.reply_body = []u8{len: gz_ps.len()}
	unsafe { vmemcpy(mt1.reply_body.data, gz_ps.bytes().data, gz_ps.len()) }

	mut exp1 := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 16384
			max_batch_bytes: 8192
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name: 'gzip-ok'
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt1
	}) or { panic(err) }
	defer {
		exp1.destroy()
	}
	ls1 := exp1.log_sink() or { panic(err) }
	for i := 0; i < 4; i++ {
		ls1.write(make_test_log('msg', 'svc', 1_700_000_000 + i, .info, []observe.AttrView{})) or {
			panic(err)
		}
	}
	mut ctx1 := bctx.background()
	rep1 := exp1.drain(mut ctx1) or { panic(err) }
	assert mt1.calls == 1
	assert rep1.sent == 2
	assert rep1.rejected == 2

	// 2. Gzip decompression bomb: 64 KiB of zeroes compresses to ~100 bytes,
	// far exceeding max_reply_bytes = 256. Must fail closed without OOM and 0 retries.
	mut bomb_plain := []u8{len: 65536}
	defer {
		unsafe { bomb_plain.free() }
	}
	bomb_enc_limits := compress.Limits{
		max_input_bytes:       131072
		max_output_bytes:      131072
		max_expansion_ratio:   1000
		min_ratio_check_bytes: 131072
		max_memory_bytes:      262144
		max_dictionary_bytes:  1
	}
	mut gz_bomb := compress.encode(bomb_plain, .gzip, .balanced, bomb_enc_limits) or {
		panic(err)
	}
	defer {
		gz_bomb.destroy()
	}
	assert gz_bomb.len() < 1024

	mut mt2 := new_mock_transport(2)
	defer {
		mt2.destroy()
	}
	mt2.content_encoding = 'gzip'
	mt2.reply_body = []u8{len: gz_bomb.len()}
	unsafe { vmemcpy(mt2.reply_body.data, gz_bomb.bytes().data, gz_bomb.len()) }

	mut exp2 := new_exporter_with_config(Config{
		limits:              Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 1024
			max_attempts:    3
		}
		service_name:        'bomb-test'
		max_reply_raw_bytes: 1024
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt2
	}) or { panic(err) }
	defer {
		exp2.destroy()
	}
	ls2 := exp2.log_sink() or { panic(err) }
	ls2.write(make_test_log('probe', 'svc', 1_700_000_000, .warn, []observe.AttrView{})) or {
		panic(err)
	}
	mut ctx2 := bctx.background()
	rep2 := exp2.drain(mut ctx2) or { panic(err) }
	assert mt2.calls == 1 // 0 retries on 200 corrupt/bomb reply
	assert rep2.sent == 0
	assert rep2.unknown_outcome == 1

	// 2b. Compressed wire reply exceeding max_reply_raw_bytes rejected before decompression.
	mut mt2b := new_mock_transport(2)
	defer {
		mt2b.destroy()
	}
	mt2b.content_encoding = 'gzip'
	mt2b.raw_body_override = 2048
	mt2b.reply_body = []u8{len: gz_ps.len()}
	unsafe { vmemcpy(mt2b.reply_body.data, gz_ps.bytes().data, gz_ps.len()) }
	mut exp2b := new_exporter_with_config(Config{
		limits:              Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 1024
			max_attempts:    3
		}
		service_name:        'raw-cap-test'
		max_reply_raw_bytes: 512
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt2b
	}) or { panic(err) }
	defer {
		exp2b.destroy()
	}
	ls2b := exp2b.log_sink() or { panic(err) }
	ls2b.write(make_test_log('probe', 'svc', 1_700_000_000, .warn, []observe.AttrView{})) or {
		panic(err)
	}
	mut ctx2b := bctx.background()
	rep2b := exp2b.drain(mut ctx2b) or { panic(err) }
	assert mt2b.calls == 1
	assert rep2b.unknown_outcome == 1

	// 3. Unsupported Content-Encoding ("br") rejected cleanly.
	mut mt3 := new_mock_transport(2)
	defer {
		mt3.destroy()
	}
	mt3.content_encoding = 'br'
	mut exp3 := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 256
			max_attempts:    3
		}
		service_name: 'br-test'
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt3
	}) or { panic(err) }
	defer {
		exp3.destroy()
	}
	ls3 := exp3.log_sink() or { panic(err) }
	ls3.write(make_test_log('probe', 'svc', 1_700_000_000, .warn, []observe.AttrView{})) or {
		panic(err)
	}
	mut ctx3 := bctx.background()
	rep3 := exp3.drain(mut ctx3) or { panic(err) }
	assert mt3.calls == 1
	assert rep3.unknown_outcome == 1
}

fn test_400_bad_request_stops_immediately() {
	mut mt := new_mock_transport(2)
	defer {
		mt.destroy()
	}
	mt.status_seq = [400]

	mut exp := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    5
		}
		service_name: 'bad-req'
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt
	}) or { panic(err) }
	defer {
		exp.destroy()
	}
	ss := exp.span_sink() or { panic(err) }
	ss.write(make_test_span('op', 's', 1_700_000_000, 1_700_000_001, 1, 1, []observe.AttrView{})) or {
		panic(err)
	}
	ss.write(make_test_span('op2', 's', 1_700_000_001, 1_700_000_002, 2, 2, []observe.AttrView{})) or {
		panic(err)
	}
	mut ctx := bctx.background()
	rep := exp.drain(mut ctx) or { panic(err) }
	assert mt.calls == 1 // Strictly 1 attempt total
	assert rep.sent == 0
	assert rep.rejected == 2
	assert rep.pending_bytes == 0
	assert rep.reserved_bytes == 0
}

fn test_429_retry_after_honoured_and_deadline_exceeded_stops_immediately() {
	// 2025-01-01T00:00:00Z == 1735689600 (Wednesday)
	wall := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 0, .manual) or { panic(err) }
	mut mc := bclock.new_manual_clock(wall, 10_000_000_000) or { panic(err) }
	defer {
		mc.destroy()
	}
	clk_ref := observe.manual_clock_ref(mc) or { panic(err) }
	mono_src := mc.monotonic_source() or { panic(err) }

	// Case A: Retry-After: 5s fits inside 10s ctx deadline -> sleeps exact 5s and succeeds on attempt 2.
	mut mt_ok := new_mock_transport(4)
	defer {
		mt_ok.destroy()
	}
	mt_ok.status_seq = [429, 200]
	mt_ok.retry_after_seq = ['5', '']
	mut rec_ok := new_sleep_recorder(mut mc, 8)
	defer {
		rec_ok.destroy()
	}

	mut exp_ok := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name: 'retry-ok'
		clock:        clk_ref
		sleep_fn:     virtual_sleep_cb
		sleep_data:   &rec_ok
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt_ok
	}) or { panic(err) }
	defer {
		exp_ok.destroy()
	}
	ss_ok := exp_ok.span_sink() or { panic(err) }
	ss_ok.write(make_test_span('op', 's', 1_735_689_600, 1_735_689_601, 1, 1, []observe.AttrView{})) or {
		panic(err)
	}

	mut root := bctx.background_with_clock(mono_src) or { panic(err) }
	mut ctx_10s, mut cancel_10s := bctx.with_timeout_bounded(mut root, 10 * time.second,
		4, 4) or { panic(err) }
	defer {
		cancel_10s.close()
		ctx_10s.destroy()
	}
	rep_ok := exp_ok.drain(mut ctx_10s) or { panic(err) }
	assert mt_ok.calls == 2
	assert rec_ok.delays.len == 1
	assert rec_ok.delays[0] == 5_000_000_000
	assert rep_ok.sent == 1
	assert !rep_ok.retry_deferred

	// Case B: Retry-After: 5s exceeds remaining 2s ctx deadline -> STOP immediately, 0 sleeps, 1 attempt!
	mut mt_stop := new_mock_transport(4)
	defer {
		mt_stop.destroy()
	}
	mt_stop.status_seq = [429, 200]
	mt_stop.retry_after_seq = ['5', '']
	mut rec_stop := new_sleep_recorder(mut mc, 8)
	defer {
		rec_stop.destroy()
	}

	mut exp_stop := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name: 'retry-stop'
		clock:        clk_ref
		sleep_fn:     virtual_sleep_cb
		sleep_data:   &rec_stop
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt_stop
	}) or { panic(err) }
	defer {
		exp_stop.destroy()
	}
	ss_stop := exp_stop.span_sink() or { panic(err) }
	ss_stop.write(make_test_span('op', 's', 1_735_689_600, 1_735_689_601, 2, 2, []observe.AttrView{})) or {
		panic(err)
	}

	mut ctx_2s, mut cancel_2s := bctx.with_timeout_bounded(mut root, 2 * time.second, 4,
		4) or { panic(err) }
	defer {
		cancel_2s.close()
		ctx_2s.destroy()
	}
	rep_stop := exp_stop.drain(mut ctx_2s) or { panic(err) }
	assert mt_stop.calls == 1 // NEVER retries early!
	assert rec_stop.delays.len == 0
	assert rep_stop.retry_deferred
	assert rep_stop.next_retry_delay_ns == 5_000_000_000
	assert rep_stop.pending_records == 1
	assert rep_stop.retry_bytes > 0

	// Case C: RFC 9110 IMF-fixdate Retry-After ("Wed, 01 Jan 2025 00:00:12 GMT" at wall 00:00:05Z -> 7s).
	mut mt_date := new_mock_transport(4)
	defer {
		mt_date.destroy()
	}
	mt_date.status_seq = [429, 200]
	mt_date.retry_after_seq = ['Wed, 01 Jan 2025 00:00:12 GMT', '']
	mut rec_date := new_sleep_recorder(mut mc, 8)
	defer {
		rec_date.destroy()
	}
	mut exp_date := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name: 'retry-imf'
		clock:        clk_ref
		sleep_fn:     virtual_sleep_cb
		sleep_data:   &rec_date
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt_date
	}) or { panic(err) }
	defer {
		exp_date.destroy()
	}
	ls_date := exp_date.log_sink() or { panic(err) }
	ls_date.write(make_test_log('hi', 'svc', 1_735_689_605, .info, []observe.AttrView{})) or {
		panic(err)
	}
	mut ctx_20s, mut cancel_20s := bctx.with_timeout_bounded(mut root, 20 * time.second,
		4, 4) or { panic(err) }
	defer {
		cancel_20s.close()
		ctx_20s.destroy()
	}
	rep_date := exp_date.drain(mut ctx_20s) or { panic(err) }
	assert mt_date.calls == 2
	assert rec_date.delays.len == 1
	assert rec_date.delays[0] == 7_000_000_000
	assert rep_date.sent == 1
}

fn test_parse_retry_after_delta_and_imf_fixdate() {
	assert (parse_retry_after_ns('0', 1_700_000_000) or { panic(err) }) == 0
	assert (parse_retry_after_ns('  120 \t', 1_700_000_000) or { panic(err) }) == 120_000_000_000
	// Sun, 06 Nov 1994 08:49:37 GMT == 784111777
	assert (parse_retry_after_ns('Sun, 06 Nov 1994 08:49:37 GMT', 784_111_767) or { panic(err) }) == 10_000_000_000
	// Past date clamps to 0
	assert (parse_retry_after_ns('Sun, 06 Nov 1994 08:49:37 GMT', 784_111_800) or { panic(err) }) == 0
	// Leap day 2024-02-29 (Thursday)
	assert (parse_retry_after_ns('Thu, 29 Feb 2024 00:00:05 GMT', 1_709_164_800) or { panic(err) }) == 5_000_000_000

	// Reject malformed, weekday mismatch, non-leap Feb 29, overflow
	mut bad := [
		'',
		'-5',
		'12s',
		'99999999999999999999',
		'Mon, 06 Nov 1994 08:49:37 GMT', // 1994-11-06 was Sunday
		'Sat, 29 Feb 2025 00:00:00 GMT', // 2025 not leap year
		'Sun, 06 Nov 1994 08:49:37 UTC', // must be GMT
	]
	defer {
		unsafe { (&array(&bad)).free() }
	}
	for s in bad {
		if _ := parse_retry_after_ns(s, 1_700_000_000) {
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_retry_after
			errors.destroy_error(err)
		}
	}
}

fn test_trace_log_correlation_and_redaction_end_to_end() {
	wall := bclock.new_timestamp(1_735_689_600, 500_000_000, 0, .utc_z, 9, .manual) or {
		panic(err)
	}
	mut mc := bclock.new_manual_clock(wall, 1_000_000) or { panic(err) }
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc) or { panic(err) }
	mut id_gen := observe.new_id_generator(1337) or { panic(err) }
	defer {
		id_gen.destroy()
	}
	mut sens_keys := ['password', 'token', 'secret', 'api_key']
	defer {
		unsafe { (&array(&sens_keys)).free() }
	}
	mut sens_subs := ['SECRET_SENTINEL_']
	defer {
		unsafe { (&array(&sens_subs)).free() }
	}
	mut red := observe.new_redactor(observe.RedactionConfig{
		policy:                     errors.RedactionPolicy{
			sensitive_keys: sens_keys
			replacement:    '[REDACTED]'
		}
		sensitive_value_substrings: sens_subs
		max_key_bytes:              64
		max_value_bytes:            256
		max_input_bytes:            1024
		value_overflow:             .truncate
	}) or { panic(err) }
	defer {
		red.destroy()
	}

	mut mt := new_mock_transport(4)
	defer {
		mt.destroy()
	}
	mut res_attrs := [
		ResourceAttr{
			key:   'service.version'
			value: '1.2.3'
		},
	]
	defer {
		unsafe { res_attrs.free() }
	}
	mut exp := new_exporter_with_config(Config{
		limits:         Limits{
			max_queue_bytes: 32768
			max_batch_bytes: 16384
			max_reply_bytes: 2048
			max_attempts:    2
		}
		service_name:   'checkout-service'
		scope_name:     'checkout.core'
		scope_version:  '0.1.0'
		resource_attrs: res_attrs
		clock:          clk
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt
	}) or { panic(err) }
	defer {
		exp.destroy()
	}

	mut tracer := traces.new_tracer(traces.TracerConfig{
		scope_name:          'checkout.core'
		sampler:             traces.SamplerConfig{
			kind: .always_on
		}
		max_attrs_per_span:  12
		max_events_per_span: 4
		max_attrs_per_event: 4
		max_name_bytes:      128
		overflow:            .truncate
		redactor:            red.ref() or { panic(err) }
		clock:               clk
		id_gen:              id_gen.ref() or { panic(err) }
		sink:                exp.span_sink() or { panic(err) }
	}) or { panic(err) }
	defer {
		tracer.destroy()
	}

	mut logger := logs.new_logger(logs.LoggerConfig{
		target:            'checkout.core'
		min_level:         .info
		max_attrs:         8
		max_message_bytes: 256
		overflow:          .truncate
		redactor:          red.ref() or { panic(err) }
		clock:             clk
		sink:              exp.log_sink() or { panic(err) }
	}) or { panic(err) }
	defer {
		logger.destroy()
	}

	secret := 'SECRET_SENTINEL_XYZ987'
	mut span := tracer.start_span('POST /checkout', .server) or { panic(err) }
	defer {
		span.destroy()
	}
	span.set_attr(observe.attr_str('http.method', 'POST')) or { panic(err) }
	span.set_attr(observe.attr_int('http.status', 201)) or { panic(err) }
	span.set_attr(observe.attr_int('delta', -42)) or { panic(err) }
	span.set_attr(observe.attr_uint('big_uint', u64(max_i64) + 77)) or { panic(err) }
	span.set_attr(observe.attr_float('latency_ms', 12.5)) or { panic(err) }
	span.set_attr(observe.attr_bool('cached', true)) or { panic(err) }
	span.set_attr(observe.attr_str('api_token', secret)) or { panic(err) }
	mut ev_attrs := [observe.attr_str('event.detail', 'charged')]
	defer {
		unsafe { ev_attrs.free() }
	}
	span.add_event('payment.done', ev_attrs) or { panic(err) }
	tc := span.context()

	mut log_attrs := [
		observe.attr_str('user_password', secret),
		observe.attr_str('note', 'bearer SECRET_SENTINEL_XYZ987'),
		observe.attr_int('items', 3),
	]
	defer {
		unsafe { log_attrs.free() }
	}
	logger.emit_with_trace(.err, tc, 'payment failed secret=SECRET_SENTINEL_XYZ987', log_attrs) or {
		panic(err)
	}
	mc.advance(10 * time.millisecond) or { panic(err) }
	span.set_status(.err, 'declined') or { panic(err) }
	span.end() or { panic(err) }

	mono_src := mc.monotonic_source() or { panic(err) }
	mut ctx := bctx.background_with_clock(mono_src) or { panic(err) }
	rep := exp.drain(mut ctx) or { panic(err) }
	assert rep.sent == 2
	assert mt.captured.len == 2

	trace_body := mt.captured[0].body
	log_body := mt.captured[1].body
	assert mt.captured[0].path == '/v1/traces'
	assert mt.captured[1].path == '/v1/logs'

	// Secret sentinel MUST NOT appear anywhere in either OTLP wire payload!
	assert !bytes_contain_ascii(trace_body, secret)
	assert !bytes_contain_ascii(log_body, secret)
	assert bytes_contain_ascii(trace_body, '[REDACTED]')
	assert bytes_contain_ascii(log_body, '[REDACTED]')
	assert bytes_contain_ascii(trace_body, 'checkout-service')
	assert bytes_contain_ascii(log_body, 'checkout-service')

	// Identical 16-byte trace_id and 8-byte span_id present in BOTH payloads!
	tid_arr := tc.trace_id().raw_bytes()
	sid_arr := tc.span_id().raw_bytes()
	mut tid_bytes := []u8{len: 16}
	mut sid_bytes := []u8{len: 8}
	defer {
		unsafe {
			tid_bytes.free()
			sid_bytes.free()
		}
	}
	for i := 0; i < 16; i++ {
		tid_bytes[i] = tid_arr[i]
	}
	for i := 0; i < 8; i++ {
		sid_bytes[i] = sid_arr[i]
	}
	assert bytes_contain_slice(trace_body, tid_bytes)
	assert bytes_contain_slice(trace_body, sid_bytes)
	assert bytes_contain_slice(log_body, tid_bytes)
	assert bytes_contain_slice(log_body, sid_bytes)
}

struct DrainerProbeState {
mut:
	exp                   Exporter
	in_send_entered       &sync.Mutex = unsafe { nil }
	entered               bool
	allow_exit            bool
	reentrant_err_code    int
	concurrent_drain_code int
	producer_ok           bool
}

fn blocking_send_cb(user_data voidptr, _ RequestView, mut _ []u8, mut _ bctx.Context) !HttpReply {
	mut p := unsafe { &DrainerProbeState(user_data) }
	// 1. Verify re-entrant telemetry on same drainer thread is rejected cleanly.
	ss := p.exp.span_sink() or { panic(err) }
	if _ := ss.write(make_test_span('reentrant', 's', 1_700_000_000, 1_700_000_001, 9,
		9, []observe.AttrView{}))
	{
		p.reentrant_err_code = 0
	} else {
		p.reentrant_err_code = errors.code_of(err)
		errors.destroy_error(err)
	}

	p.in_send_entered.lock()
	p.entered = true
	p.in_send_entered.unlock()

	for {
		p.in_send_entered.lock()
		done := p.allow_exit
		p.in_send_entered.unlock()
		if done {
			break
		}
		time.sleep(200 * time.microsecond)
	}
	return HttpReply{
		status_code:  200
		content_type: protobuf_content_type
		body_len:     0
	}
}

fn concurrent_drainer_worker(p &DrainerProbeState) {
	mut st := unsafe { &DrainerProbeState(p) }
	mut ctx := bctx.background()
	if _ := st.exp.drain(mut ctx) {
		st.in_send_entered.lock()
		st.concurrent_drain_code = 0
		st.in_send_entered.unlock()
	} else {
		code := errors.code_of(err)
		errors.destroy_error(err)
		st.in_send_entered.lock()
		st.concurrent_drain_code = code
		st.in_send_entered.unlock()
	}
}

fn concurrent_producer_during_io_worker(p &DrainerProbeState) {
	mut st := unsafe { &DrainerProbeState(p) }
	ls := st.exp.log_sink() or { return }
	ls.write(make_test_log('during-io', 's', 1_700_000_001, .info, []observe.AttrView{})) or {
		errors.destroy_error(err)
		return
	}
	st.in_send_entered.lock()
	st.producer_ok = true
	st.in_send_entered.unlock()
}

fn drain_runner_worker(p &DrainerProbeState) {
	mut st := unsafe { &DrainerProbeState(p) }
	mut ctx := bctx.background()
	_ = st.exp.drain(mut ctx) or {
		errors.destroy_error(err)
		return
	}
}

fn test_single_drainer_zero_lock_during_io_and_no_reentrant_telemetry() {
	mut probe := &DrainerProbeState{
		in_send_entered: sync.new_mutex()
	}
	defer {
		probe.exp.destroy()
		probe.in_send_entered.destroy()
		unsafe {
			free(probe.in_send_entered)
			free(probe)
		}
	}
	probe.exp = new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 16384
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    1
		}
		service_name: 'lock-probe'
	}, TransportRef{
		send_fn:   blocking_send_cb
		user_data: voidptr(probe)
	}) or { panic(err) }

	ss := probe.exp.span_sink() or { panic(err) }
	ss.write(make_test_span('initial', 's', 1_700_000_000, 1_700_000_001, 1, 1, []observe.AttrView{})) or {
		panic(err)
	}

	t_drain := spawn drain_runner_worker(probe)
	for {
		probe.in_send_entered.lock()
		ent := probe.entered
		probe.in_send_entered.unlock()
		if ent {
			break
		}
		time.sleep(200 * time.microsecond)
	}

	// While drain() is blocked inside send_fn:
	// 1) A second drain() fails immediately with err_drainer_busy.
	t_busy := spawn concurrent_drainer_worker(probe)
	t_busy.wait()
	// 2) A producer on another thread enqueues without blocking on send_fn (mutex released during I/O!).
	t_prod := spawn concurrent_producer_during_io_worker(probe)
	t_prod.wait()

	probe.in_send_entered.lock()
	assert probe.concurrent_drain_code == err_drainer_busy
	assert probe.producer_ok
	assert probe.reentrant_err_code == err_reentrant_export
	probe.allow_exit = true
	probe.in_send_entered.unlock()

	t_drain.wait()
	rep := probe.exp.report()
	assert rep.sent == 2 // initial span + log enqueued during I/O
	assert rep.dropped_local == 2 // re-entrant span rejected during both send_fn calls
}

fn test_transport_timeout_and_502_503_exhaustion_counters() {
	wall := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 0, .manual) or { panic(err) }
	mut mc := bclock.new_manual_clock(wall, 1_000_000) or { panic(err) }
	defer {
		mc.destroy()
	}
	mono_src := mc.monotonic_source() or { panic(err) }

	// 1. Transport error exhausting max_attempts -> unknown_outcome
	mut mt1 := new_mock_transport(2)
	defer {
		mt1.destroy()
	}
	mt1.fail_transport = true
	mut rec1 := new_sleep_recorder(mut mc, 8)
	defer {
		rec1.destroy()
	}
	mut exp1 := new_exporter_with_config(Config{
		limits:        Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name:  'tout'
		retry_base_ms: 50
		retry_max_ms:  500
		jitter_seed:   99
		sleep_fn:      virtual_sleep_cb
		sleep_data:    &rec1
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt1
	}) or { panic(err) }
	defer {
		exp1.destroy()
	}
	ls1 := exp1.log_sink() or { panic(err) }
	ls1.write(make_test_log('m1', 's', 1_735_689_600, .err, []observe.AttrView{})) or { panic(err) }
	mut ctx1 := bctx.background_with_clock(mono_src) or { panic(err) }
	rep1 := exp1.drain(mut ctx1) or { panic(err) }
	assert mt1.calls == 3
	assert rec1.delays.len == 2
	assert rep1.unknown_outcome == 1
	assert rep1.sent == 0
	assert rep1.pending_bytes == 0

	// 2. 503 exhausting max_attempts -> rejected; 502 exhausting max_attempts -> unknown_outcome
	mut mt2 := new_mock_transport(2)
	defer {
		mt2.destroy()
	}
	mt2.status_seq = [503]
	mut rec2 := new_sleep_recorder(mut mc, 8)
	defer {
		rec2.destroy()
	}
	mut exp2 := new_exporter_with_config(Config{
		limits:        Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    2
		}
		service_name:  's503'
		retry_base_ms: 20
		retry_max_ms:  200
		jitter_seed:   99
		sleep_fn:      virtual_sleep_cb
		sleep_data:    &rec2
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt2
	}) or { panic(err) }
	defer {
		exp2.destroy()
	}
	ls2 := exp2.log_sink() or { panic(err) }
	ls2.write(make_test_log('m2', 's', 1_735_689_600, .err, []observe.AttrView{})) or { panic(err) }
	rep2 := exp2.drain(mut ctx1) or { panic(err) }
	assert mt2.calls == 2
	assert rep2.rejected == 1
	assert rep2.unknown_outcome == 0

	// 3. 500 -> non-retryable unknown_outcome (1 attempt); 501 -> non-retryable rejected (1 attempt); 504 -> retryable unknown_outcome
	mut mt3 := new_mock_transport(2)
	defer {
		mt3.destroy()
	}
	mt3.status_seq = [500]
	mut exp3 := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 4096
			max_batch_bytes: 2048
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name: 's500'
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt3
	}) or { panic(err) }
	defer {
		exp3.destroy()
	}
	ls3 := exp3.log_sink() or { panic(err) }
	ls3.write(make_test_log('m500', 's', 1_735_689_600, .err, []observe.AttrView{})) or {
		panic(err)
	}
	rep3 := exp3.drain(mut ctx1) or { panic(err) }
	assert mt3.calls == 1
	assert rep3.unknown_outcome == 1

	mut mt4 := new_mock_transport(2)
	defer {
		mt4.destroy()
	}
	mt4.status_seq = [501]
	mut exp4 := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 4096
			max_batch_bytes: 2048
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name: 's501'
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt4
	}) or { panic(err) }
	defer {
		exp4.destroy()
	}
	ls4 := exp4.log_sink() or { panic(err) }
	ls4.write(make_test_log('m501', 's', 1_735_689_600, .err, []observe.AttrView{})) or {
		panic(err)
	}
	rep4 := exp4.drain(mut ctx1) or { panic(err) }
	assert mt4.calls == 1
	assert rep4.rejected == 1

	mut mt5 := new_mock_transport(2)
	defer {
		mt5.destroy()
	}
	mt5.status_seq = [504]
	mut rec5 := new_sleep_recorder(mut mc, 8)
	defer {
		rec5.destroy()
	}
	mut exp5 := new_exporter_with_config(Config{
		limits:        Limits{
			max_queue_bytes: 4096
			max_batch_bytes: 2048
			max_reply_bytes: 512
			max_attempts:    2
		}
		service_name:  's504'
		retry_base_ms: 10
		retry_max_ms:  50
		jitter_seed:   5
		sleep_fn:      virtual_sleep_cb
		sleep_data:    &rec5
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt5
	}) or { panic(err) }
	defer {
		exp5.destroy()
	}
	ls5 := exp5.log_sink() or { panic(err) }
	ls5.write(make_test_log('m504', 's', 1_735_689_600, .err, []observe.AttrView{})) or {
		panic(err)
	}
	rep5 := exp5.drain(mut ctx1) or { panic(err) }
	assert mt5.calls == 2
	assert rep5.unknown_outcome == 1
}

fn test_decode_export_response_and_multi_scope_and_context_errors() {
	// Valid partial_success decode + destroy()
	wire := encode_partial_success_reply(7, 'partial reject')
	defer {
		unsafe { wire.free() }
	}
	mut ps := decode_export_response(wire) or { panic(err) }
	defer {
		ps.destroy()
	}
	assert ps.rejected == 7
	assert ps.error_message == 'partial reject'

	// Empty body -> 0 rejected
	mut empty_ps := decode_export_response([]u8{}) or { panic(err) }
	defer {
		empty_ps.destroy()
	}
	assert empty_ps.rejected == 0

	// Corrupt wire type (3 = deprecated start-group) rejected
	mut bad_wire := [u8(0x0b)]
	defer {
		unsafe { bad_wire.free() }
	}
	if mut p := decode_export_response(bad_wire) {
		p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_reply
		errors.destroy_error(err)
	}

	// Context errors + multi-scope FIFO batch split + parent_span_id
	mut mt := new_mock_transport(8)
	defer {
		mt.destroy()
	}
	mut exp := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 16384
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    1
		}
		service_name: 'multi-scope'
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt
	}) or { panic(err) }
	defer {
		exp.destroy()
	}

	// Uninitialized context fails closed
	mut zero_ctx := bctx.Context{}
	if _ := exp.drain(mut zero_ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_context
		errors.destroy_error(err)
	}

	// Canceled context at entry fails closed without calling transport
	mut bg := bctx.background()
	mut cctx, mut cancel := bctx.with_cancel_bounded(mut bg, 4, 4) or { panic(err) }
	defer {
		cancel.close()
		cctx.destroy()
	}
	cancel.cancel()
	if _ := exp.drain(mut cctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_canceled
		errors.destroy_error(err)
	}
	assert mt.calls == 0

	// Interleaved scopes preserve FIFO order via distinct ScopeSpans batches.
	ss := exp.span_sink() or { panic(err) }
	mut p_raw := [8]u8{}
	p_raw[0] = 0xaa
	p_raw[7] = 0xbb
	parent_sid := observe.span_id_from_bytes(p_raw) or { panic(err) }
	base_sp := make_test_span('child', 'scope-a', 1_700_000_000, 1_700_000_001, 1, 2, []observe.AttrView{})
	child_sp := traces.SpanView{
		scope_name:     base_sp.scope_name
		name:           base_sp.name
		kind:           base_sp.kind
		trace_ctx:      base_sp.trace_ctx
		has_parent:     true
		parent_span_id: parent_sid
		start_time:     base_sp.start_time
		end_time:       base_sp.end_time
		status:         .ok
	}
	ss.write(child_sp) or { panic(err) }
	ss.write(make_test_span('mid', 'scope-b', 1_700_000_001, 1_700_000_002, 2, 3, []observe.AttrView{})) or {
		panic(err)
	}
	ss.write(make_test_span('end', 'scope-a', 1_700_000_002, 1_700_000_003, 3, 4, []observe.AttrView{})) or {
		panic(err)
	}

	rep := exp.drain(mut bg) or { panic(err) }
	assert rep.sent == 3
	assert mt.calls == 3
	assert bytes_contain_ascii(mt.captured[0].body, 'scope-a')
	assert bytes_contain_ascii(mt.captured[1].body, 'scope-b')
	assert bytes_contain_ascii(mt.captured[2].body, 'scope-a')
}

struct ReentrantDestroyState {
mut:
	exp   Exporter
	calls int
}

fn reentrant_destroy_send_cb(user_data voidptr, _ RequestView, mut _ []u8, mut _ bctx.Context) !HttpReply {
	mut st := unsafe { &ReentrantDestroyState(user_data) }
	st.calls++
	// Verify mid-drain conservation: inflight record is counted in pending_records!
	mid := st.exp.report()
	assert mid.inflight_bytes > 0
	assert mid.pending_records == 1
	assert mid.sent + mid.rejected + mid.dropped_local + mid.unknown_outcome + mid.pending_records == 1
	// Call destroy() re-entrantly from inside send_fn: must defer safely with 0 UAF / 0 leaks!
	st.exp.destroy()
	return HttpReply{
		status_code:  200
		content_type: protobuf_content_type
		body_len:     0
	}
}

fn test_reentrant_destroy_from_send_fn_no_uaf_and_no_leak() {
	mut st := &ReentrantDestroyState{}
	defer {
		unsafe { free(st) }
	}
	st.exp = new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    2
		}
		service_name: 'reentrant-destroy'
	}, TransportRef{
		send_fn:   reentrant_destroy_send_cb
		user_data: voidptr(st)
	}) or { panic(err) }

	ls := st.exp.log_sink() or { panic(err) }
	ls.write(make_test_log('bye', 'svc', 1_735_689_600, .info, []observe.AttrView{})) or {
		panic(err)
	}
	mut ctx := bctx.background()
	rep := st.exp.drain(mut ctx) or { panic(err) }
	assert st.calls == 1
	assert rep.sent == 1
	assert rep.pending_records == 0
	assert st.exp.is_closed()
	// Idempotent second destroy after deferred reclamation.
	st.exp.destroy()
}

fn test_retry_after_capped_clock_domain_mismatch_and_multi_signal_deadline_stop() {
	wall := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 0, .manual) or { panic(err) }
	mut mc1 := bclock.new_manual_clock(wall, 1_000_000_000) or { panic(err) }
	defer {
		mc1.destroy()
	}
	mut mc2 := bclock.new_manual_clock(wall, 1_000_000_000) or { panic(err) }
	defer {
		mc2.destroy()
	}
	mono1 := mc1.monotonic_source() or { panic(err) }
	mono2 := mc2.monotonic_source() or { panic(err) }

	// 1. Extreme Retry-After ("4000000000" ~126 years) is strictly clamped to max_retry_after_ms (5000ms).
	mut mt := new_mock_transport(4)
	defer {
		mt.destroy()
	}
	mt.status_seq = [429, 200]
	mt.retry_after_seq = ['4000000000', '']
	mut exp := new_exporter_with_config(Config{
		limits:             Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name:       'cap-ra'
		max_retry_after_ms: 5_000
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt
	}) or { panic(err) }
	defer {
		exp.destroy()
	}
	ss := exp.span_sink() or { panic(err) }
	ls := exp.log_sink() or { panic(err) }
	ss.write(make_test_span('sp', 's', 1_735_689_600, 1_735_689_601, 1, 1, []observe.AttrView{})) or {
		panic(err)
	}
	ls.write(make_test_log('lg', 's', 1_735_689_600, .info, []observe.AttrView{})) or { panic(err) }

	// 2. Deadline deferral with BOTH traces and logs queued stops the entire drain() immediately (1 call total!).
	mut root1 := bctx.background_with_clock(mono1) or { panic(err) }
	mut ctx_2s, mut cancel_2s := bctx.with_timeout_bounded(mut root1, 2 * time.second,
		4, 4) or { panic(err) }
	defer {
		cancel_2s.close()
		ctx_2s.destroy()
	}
	rep1 := exp.drain(mut ctx_2s) or { panic(err) }
	assert mt.calls == 1 // Stopped immediately; did NOT proceed to send logs after deadline deferral!
	assert rep1.retry_deferred
	assert rep1.next_retry_delay_ns == 5_000_000_000 // Clamped to max_retry_after_ms = 5s!
	assert rep1.pending_records == 2

	// 3. Draining with a context from a DIFFERENT monotonic clock domain fails closed with err_clock_domain_mismatch.
	mut ctx_other := bctx.background_with_clock(mono2) or { panic(err) }
	if _ := exp.drain(mut ctx_other) {
		assert false
	} else {
		assert errors.code_of(err) == err_clock_domain_mismatch
		errors.destroy_error(err)
	}
	assert exp.report().pending_records == 2 // Parked batch preserved untouched!

	// 4. Advance mc1 past the clamped 5s cap -> signal unblocks and delivers both records!
	mc1.advance(5 * time.second) or { panic(err) }
	rep2 := exp.drain(mut root1) or { panic(err) }
	assert rep2.sent == 2
	assert rep2.pending_records == 0
	assert !rep2.retry_deferred
}

fn test_repeated_partial_success_merge_and_boundary_errors() {
	// Protobuf merge semantics:
	// Submessage 1: rejected=3, error_message="first"
	// Submessage 2: explicit rejected=0, explicit error_message="" -> MUST overwrite to 0 and ""!
	mut wire := [
		// field 1 (partial_success): len 9 -> [0x08, 0x03, 0x12, 0x05, 'f','i','r','s','t']
		u8(0x0a),
		0x09,
		0x08,
		0x03,
		0x12,
		0x05,
		`f`,
		`i`,
		`r`,
		`s`,
		`t`,
		// field 1 (partial_success): len 4 -> [0x08, 0x00, 0x12, 0x00] (explicit 0 and explicit "")
		0x0a,
		0x04,
		0x08,
		0x00,
		0x12,
		0x00,
	]
	defer {
		unsafe { wire.free() }
	}
	mut ps := decode_export_response(wire) or { panic(err) }
	defer {
		ps.destroy()
	}
	assert ps.rejected == 0
	assert ps.error_message == ''

	// Submessage 1: rejected=3, error_message="keep"; Submessage 2: empty submessage -> preserves 3 and "keep"
	mut wire2 := [
		u8(0x0a),
		0x08,
		0x08,
		0x03,
		0x12,
		0x04,
		`k`,
		`e`,
		`e`,
		`p`,
		0x0a,
		0x00,
	]
	defer {
		unsafe { wire2.free() }
	}
	mut ps2 := decode_export_response(wire2) or { panic(err) }
	defer {
		ps2.destroy()
	}
	assert ps2.rejected == 3
	assert ps2.error_message == 'keep'

	// Timestamp overflow at max_sec (18_446_744_073s + 709_551_616ns) returns err_invalid_record consistently.
	ts_ov := bclock.new_timestamp(18_446_744_073, 709_551_616, 0, .utc_z, 9, .manual) or {
		panic(err)
	}
	if _ := timestamp_to_unix_nano(ts_ov) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_record
		errors.destroy_error(err)
	}

	// retry_base_ms == 0 with retry_max_ms > 0 fails closed with err_invalid_config.
	mut mt := new_mock_transport(1)
	defer {
		mt.destroy()
	}
	if mut e := new_exporter_with_config(Config{
		limits:        Limits{
			max_queue_bytes: 4096
			max_batch_bytes: 2048
			max_reply_bytes: 512
			max_attempts:    2
		}
		service_name:  'bad-base'
		retry_base_ms: 0
		retry_max_ms:  1000
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt
	})
	{
		e.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}
