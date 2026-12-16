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
	mtx                       &sync.Mutex = unsafe { nil }
	calls                     int
	status_seq                []int
	retry_after_seq           []string
	reply_body                []u8
	content_encoding          string
	has_content_type_override bool
	content_type_override     string
	raw_body_override         u64
	fail_transport            bool
	fail_first_n              int
	captured                  []CapturedReq
	capture_limit             int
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
	ct := if m.has_content_type_override { m.content_type_override } else { protobuf_content_type }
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
		content_type:     ct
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
	mut re_code := 0
	if _ := ss.write(make_test_span('reentrant', 's', 1_700_000_000, 1_700_000_001, 9,
		9, []observe.AttrView{}))
	{
		re_code = 0
	} else {
		re_code = errors.code_of(err)
		errors.destroy_error(err)
	}

	p.in_send_entered.lock()
	p.reentrant_err_code = re_code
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
	ls := st.exp.log_sink() or {
		errors.destroy_error(err)
		return
	}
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

fn test_http_path_and_resource_delimiter_hardening() {
	mut mt := new_mock_transport(2)
	defer {
		mt.destroy()
	}
	tref := TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt
	}
	valid_l := Limits{
		max_queue_bytes: 8192
		max_batch_bytes: 4096
		max_reply_bytes: 512
		max_attempts:    2
	}

	// Reject CRLF, space, fragment, backslash, protocol-relative //, brackets, malformed %XX, non-ASCII, and C1 control bytes in paths.
	mut bad_paths := [
		'/v1/traces\r\nX-Injected: 1',
		'/v1/traces\nX-Injected: 1',
		'/v1/traces HTTP/1.1',
		'/v1/traces#fragment',
		'/v1\\traces',
		'//evil.example/v1/traces',
		'/v1/[traces]',
		'/v1/traces%',
		'/v1/traces%2',
		'/v1/traces%ZZ',
		'/v1/tràces',
		'/v1/traces\xc2\x85',
		'/v1/traces"bad',
		'/v1/traces<script>',
	]
	defer {
		unsafe { (&array(&bad_paths)).free() }
	}
	for p in bad_paths {
		if mut e := new_exporter_with_config(Config{
			limits:       valid_l
			service_name: 'svc'
			traces_path:  p
		}, tref)
		{
			e.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_config
			errors.destroy_error(err)
		}
		if mut e := new_exporter_with_config(Config{
			limits:       valid_l
			service_name: 'svc'
			logs_path:    p
		}, tref)
		{
			e.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_config
			errors.destroy_error(err)
		}
	}

	// Reject control bytes in service.name whether supplied via service_name or resource_attrs.
	mut bad_svc_attr := [
		ResourceAttr{
			key:   'service.name'
			value: 'orders\r\nX-Evil: 1'
		},
	]
	defer {
		unsafe { bad_svc_attr.free() }
	}
	if mut e := new_exporter_with_config(Config{
		limits:         valid_l
		resource_attrs: bad_svc_attr
	}, tref)
	{
		e.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Valid ASCII origin-form path with percent-encoding and query parameters succeeds.
	mut ok_exp := new_exporter_with_config(Config{
		limits:       valid_l
		service_name: 'svc'
		traces_path:  '/otlp/v1/traces%2Fbatch?tenant=prod-1&env=eu%20west'
		logs_path:    '/otlp/v1/logs%2Fbatch?tenant=prod-1'
	}, tref) or { panic(err) }
	ok_exp.destroy()
}

fn test_200_reply_content_type_validation_and_protobuf_32bit_tag_bound() {
	// 1. Non-protobuf or CRLF-injected Content-Type on 200 OK fails closed as unknown_outcome (0 retries),
	// even when the body bytes ("00") would otherwise parse as an unknown protobuf field.
	mut bad_cts := [
		'text/html',
		'application/json',
		'   ',
		'application/x-protobuf\r\nX-Injected: 1',
		'application/x-protobuf; charset=utf-8\r\n',
		'application/x-protobuf\x00',
	]
	defer {
		unsafe { (&array(&bad_cts)).free() }
	}
	for ct in bad_cts {
		mut mt := new_mock_transport(2)
		mt.has_content_type_override = true
		mt.content_type_override = ct
		mt.reply_body = [u8(`0`), `0`] // 0x30 0x30 parses as field 6 varint 48 if Content-Type is ignored!
		mut exp := new_exporter_with_config(Config{
			limits:       Limits{
				max_queue_bytes: 8192
				max_batch_bytes: 4096
				max_reply_bytes: 512
				max_attempts:    3
			}
			service_name: 'ct-check'
		}, TransportRef{
			send_fn:   mock_send_cb
			user_data: &mt
		}) or { panic(err) }
		ls := exp.log_sink() or { panic(err) }
		ls.write(make_test_log('probe', 'svc', 1_735_689_600, .info, []observe.AttrView{})) or {
			panic(err)
		}
		mut ctx := bctx.background()
		rep := exp.drain(mut ctx) or { panic(err) }
		assert mt.calls == 1
		assert rep.sent == 0
		assert rep.unknown_outcome == 1
		exp.destroy()
		mt.destroy()
	}

	// 2. Valid application/x-protobuf with OWS/parameters or omitted empty Content-Type succeeds.
	mut ok_cts := [
		'',
		'application/x-protobuf',
		'  Application/X-Protobuf ; charset=utf-8 ',
	]
	defer {
		unsafe { (&array(&ok_cts)).free() }
	}
	for ct in ok_cts {
		mut mt := new_mock_transport(2)
		mt.has_content_type_override = true
		mt.content_type_override = ct
		mut exp := new_exporter_with_config(Config{
			limits:       Limits{
				max_queue_bytes: 8192
				max_batch_bytes: 4096
				max_reply_bytes: 512
				max_attempts:    2
			}
			service_name: 'ct-ok'
		}, TransportRef{
			send_fn:   mock_send_cb
			user_data: &mt
		}) or { panic(err) }
		ls := exp.log_sink() or { panic(err) }
		ls.write(make_test_log('ok', 'svc', 1_735_689_600, .info, []observe.AttrView{})) or {
			panic(err)
		}
		mut ctx := bctx.background()
		rep := exp.drain(mut ctx) or { panic(err) }
		assert mt.calls == 1
		assert rep.sent == 1
		assert rep.unknown_outcome == 0
		exp.destroy()
		mt.destroy()
	}

	// 3. Protobuf tags > 32-bit (tag > max_u32) rejected as corrupt in both outer and partial_success messages.
	mut bad_outer_tag := [u8(0x88), 0x80, 0x80, 0x80, 0x10, 0x01]
	defer {
		unsafe { bad_outer_tag.free() }
	}
	if mut p := decode_export_response(bad_outer_tag) {
		p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_reply
		errors.destroy_error(err)
	}

	mut bad_inner_tag := [u8(0x0a), 0x06, 0x88, 0x80, 0x80, 0x80, 0x10, 0x01]
	defer {
		unsafe { bad_inner_tag.free() }
	}
	if mut p := decode_export_response(bad_inner_tag) {
		p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_reply
		errors.destroy_error(err)
	}
}

fn test_retry_after_overflow_clamps_monotonically_and_crlf_falls_back() {
	// 1. Overflowing digits followed by CRLF/garbage MUST fail with .invalid_input, not .limit_exceeded.
	if _ := parse_retry_after_ns('99999999999999999999\r\nX-Evil: 1', 1_735_689_600) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_retry_after
		assert errors.category_of(err) == .invalid_input
		errors.destroy_error(err)
	}
	// Pure overflowing delta-seconds fails parse_retry_after_ns with .limit_exceeded.
	if _ := parse_retry_after_ns('99999999999999999999', 1_735_689_600) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_retry_after
		assert errors.category_of(err) == .limit_exceeded
		errors.destroy_error(err)
	}

	// 2. On 429 with valid overflowing Retry-After, drainer clamps monotonically to max_retry_after_ms (5s),
	// NOT falling back to short 100ms exponential backoff.
	wall := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 0, .manual) or { panic(err) }
	mut mc := bclock.new_manual_clock(wall, 1_000_000_000) or { panic(err) }
	defer {
		mc.destroy()
	}
	mono := mc.monotonic_source() or { panic(err) }
	mut root := bctx.background_with_clock(mono) or { panic(err) }

	mut mt_ov := new_mock_transport(2)
	defer {
		mt_ov.destroy()
	}
	mt_ov.status_seq = [429, 200]
	mt_ov.retry_after_seq = ['99999999999999999999', '']
	mut exp_ov := new_exporter_with_config(Config{
		limits:             Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name:       'ra-ov'
		retry_base_ms:      100
		retry_max_ms:       500
		max_retry_after_ms: 5_000
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt_ov
	}) or { panic(err) }
	defer {
		exp_ov.destroy()
	}
	ls_ov := exp_ov.log_sink() or { panic(err) }
	ls_ov.write(make_test_log('ov', 'svc', 1_735_689_600, .info, []observe.AttrView{})) or {
		panic(err)
	}
	rep_ov := exp_ov.drain(mut root) or { panic(err) }
	assert rep_ov.retry_deferred
	assert rep_ov.next_retry_delay_ns == 5_000_000_000

	// 3. On 429 with CRLF-corrupted Retry-After, drainer rejects header and falls back to bounded backoff (50..100ms).
	mut mt_crlf := new_mock_transport(2)
	defer {
		mt_crlf.destroy()
	}
	mt_crlf.status_seq = [429, 200]
	mt_crlf.retry_after_seq = ['5\r\nX-Injected: 1', '']
	mut exp_crlf := new_exporter_with_config(Config{
		limits:             Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name:       'ra-crlf'
		retry_base_ms:      100
		retry_max_ms:       500
		max_retry_after_ms: 5_000
		jitter_seed:        42
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt_crlf
	}) or { panic(err) }
	defer {
		exp_crlf.destroy()
	}
	ls_crlf := exp_crlf.log_sink() or { panic(err) }
	ls_crlf.write(make_test_log('crlf', 'svc', 1_735_689_600, .info, []observe.AttrView{})) or {
		panic(err)
	}
	rep_crlf := exp_crlf.drain(mut root) or { panic(err) }
	assert rep_crlf.retry_deferred
	assert rep_crlf.next_retry_delay_ns >= 50_000_000
	assert rep_crlf.next_retry_delay_ns <= 100_000_000
}

fn test_encoding_boundaries_non_finite_floats_redacted_and_invalid_utf8() {
	mut mt := new_mock_transport(4)
	defer {
		mt.destroy()
	}
	mut exp := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 16384
			max_batch_bytes: 8192
			max_reply_bytes: 512
			max_attempts:    2
		}
		service_name: 'enc-bounds'
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt
	}) or { panic(err) }
	defer {
		exp.destroy()
	}
	ss := exp.span_sink() or { panic(err) }
	ls := exp.log_sink() or { panic(err) }

	// Reject +Inf, -Inf, NaN in spans and logs, plus AttrKind.unset.
	mut bad_floats := [math.inf(1), math.inf(-1), math.nan()]
	defer {
		unsafe { bad_floats.free() }
	}
	for f in bad_floats {
		mut a := [observe.attr_float('f', f)]
		if _ := ss.write(make_test_span('s', 'sc', 1_735_689_600, 1_735_689_601, 1, 1, a)) {
			unsafe { a.free() }
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_record
			errors.destroy_error(err)
		}
		if _ := ls.write(make_test_log('m', 'sc', 1_735_689_600, .info, a)) {
			unsafe { a.free() }
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_record
			errors.destroy_error(err)
		}
		unsafe { a.free() }
	}
	mut unset_a := [observe.AttrView{
		key:  'u'
		kind: .unset
	}]
	defer {
		unsafe { unset_a.free() }
	}
	if _ := ls.write(make_test_log('m', 'sc', 1_735_689_600, .info, unset_a)) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_record
		errors.destroy_error(err)
	}

	// Reject invalid UTF-8 in attribute key/value and span/log strings.
	mut bad_utf8_bytes := [u8(0xff), 0xfe]
	defer {
		unsafe { bad_utf8_bytes.free() }
	}
	bad_utf8 := unsafe { tos(bad_utf8_bytes.data, bad_utf8_bytes.len) }
	if _ := ls.write(make_test_log(bad_utf8, 'sc', 1_735_689_600, .info, []observe.AttrView{})) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_record
		errors.destroy_error(err)
	}
	if _ := ss.write(make_test_span(bad_utf8, 'sc', 1_735_689_600, 1_735_689_601, 2, 2, []observe.AttrView{})) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_record
		errors.destroy_error(err)
	}

	// Reject inverted span timestamps (end < start) and pre-1970 timestamps.
	ts_pre := bclock.new_timestamp(-1, 0, 0, .utc_z, 9, .manual) or { panic(err) }
	if _ := ls.write(logs.LogRecordView{
		timestamp: ts_pre
		level:     .info
		target:    'sc'
		message:   'pre-epoch'
	})
	{
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_record
		errors.destroy_error(err)
	}
	ts_hi := bclock.new_timestamp(1_735_689_610, 0, 0, .utc_z, 9, .manual) or { panic(err) }
	ts_lo := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 9, .manual) or { panic(err) }
	base := make_test_span('inv', 'sc', 1_735_689_600, 1_735_689_601, 3, 3, []observe.AttrView{})
	if _ := ss.write(traces.SpanView{
		scope_name: 'sc'
		name:       'inv'
		kind:       .server
		trace_ctx:  base.trace_ctx
		start_time: ts_hi
		end_time:   ts_lo
		status:     .ok
	})
	{
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_record
		errors.destroy_error(err)
	}

	// Valid boundary values: min_i64, max_u64, AttrKind.redacted (default + custom marker).
	mut ok_attrs := [
		observe.attr_int('min_i', min_i64),
		observe.attr_uint('max_u', max_u64),
		observe.AttrView{
			key:     'secret_default'
			kind:    .redacted
			int_val: 999999
		},
		observe.AttrView{
			key:     'secret_custom'
			kind:    .redacted
			str_val: '***MASKED***'
		},
	]
	defer {
		unsafe { ok_attrs.free() }
	}
	ls.write(make_test_log('bounds-ok', 'sc', 1_735_689_600, .warn, ok_attrs)) or { panic(err) }
	mut ctx := bctx.background()
	rep := exp.drain(mut ctx) or { panic(err) }
	assert rep.sent == 1
	assert mt.captured.len == 1
	assert bytes_contain_ascii(mt.captured[0].body, '18446744073709551615')
	assert bytes_contain_ascii(mt.captured[0].body, '[REDACTED]')
	assert bytes_contain_ascii(mt.captured[0].body, '***MASKED***')
}

struct MidCancelState {
mut:
	cancel &bctx.Cancel = unsafe { nil }
	status int
	calls  int
}

fn mid_cancel_send_cb(user_data voidptr, _ RequestView, mut _ []u8, mut _ bctx.Context) !HttpReply {
	mut st := unsafe { &MidCancelState(user_data) }
	st.calls++
	st.cancel.cancel()
	if st.status == 0 {
		return errors.new_literal(err_transport_failed, .unavailable, 'canceled during send')
	}
	return HttpReply{
		status_code:  st.status
		content_type: protobuf_content_type
		body_len:     0
	}
}

struct ReentrantRetryState {
mut:
	exp            Exporter
	destroy_in_slp bool
	send_calls     int
	sleep_calls    int
}

fn reentrant_503_send_cb(user_data voidptr, _ RequestView, mut _ []u8, mut _ bctx.Context) !HttpReply {
	mut st := unsafe { &ReentrantRetryState(user_data) }
	st.send_calls++
	if !st.destroy_in_slp {
		st.exp.destroy()
	}
	return HttpReply{
		status_code:  503
		content_type: protobuf_content_type
		retry_after:  '1'
		body_len:     0
	}
}

fn reentrant_destroy_sleep_cb(user_data voidptr, _ u64, mut _ bctx.Context) ! {
	mut st := unsafe { &ReentrantRetryState(user_data) }
	st.sleep_calls++
	st.exp.destroy()
}

struct CloseWaitState {
mut:
	exp     Exporter
	mtx     &sync.Mutex = unsafe { nil }
	entered bool
}

fn close_wait_503_send_cb(user_data voidptr, _ RequestView, mut _ []u8, mut _ bctx.Context) !HttpReply {
	mut st := unsafe { &CloseWaitState(user_data) }
	st.mtx.lock()
	st.entered = true
	st.mtx.unlock()
	return HttpReply{
		status_code:  503
		content_type: protobuf_content_type
		retry_after:  '5'
		body_len:     0
	}
}

fn close_wait_drain_worker(st &CloseWaitState) {
	mut s := unsafe { &CloseWaitState(st) }
	mut ctx := bctx.background()
	_ = s.exp.drain(mut ctx) or {
		errors.destroy_error(err)
		return
	}
}

fn test_http_4xx_502_cancel_timeout_reentrant_retry_destroy_and_concurrent_close() {
	// 1. Permanent 4xx (401, 403, 404, 413) stop in 1 attempt with rejected == 1 and 0 leaks.
	mut perm_codes := [401, 403, 404, 413]
	defer {
		unsafe { perm_codes.free() }
	}
	for code in perm_codes {
		mut mt := new_mock_transport(2)
		mt.status_seq = [code]
		mut exp := new_exporter_with_config(Config{
			limits:       Limits{
				max_queue_bytes: 4096
				max_batch_bytes: 2048
				max_reply_bytes: 512
				max_attempts:    3
			}
			service_name: 'perm-4xx'
		}, TransportRef{
			send_fn:   mock_send_cb
			user_data: &mt
		}) or { panic(err) }
		ls := exp.log_sink() or { panic(err) }
		ls.write(make_test_log('m', 'sc', 1_735_689_600, .info, []observe.AttrView{})) or {
			panic(err)
		}
		mut bg := bctx.background()
		rep := exp.drain(mut bg) or { panic(err) }
		assert mt.calls == 1
		assert rep.rejected == 1
		assert rep.unknown_outcome == 0
		assert rep.reserved_bytes == 0
		exp.destroy()
		mt.destroy()
	}

	// 2. HTTP 502 exhausts max_attempts -> unknown_outcome == 1.
	wall := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 0, .manual) or { panic(err) }
	mut mc := bclock.new_manual_clock(wall, 1_000_000) or { panic(err) }
	defer {
		mc.destroy()
	}
	mono := mc.monotonic_source() or { panic(err) }
	mut root := bctx.background_with_clock(mono) or { panic(err) }

	mut mt502 := new_mock_transport(2)
	defer {
		mt502.destroy()
	}
	mt502.status_seq = [502]
	mut rec502 := new_sleep_recorder(mut mc, 8)
	defer {
		rec502.destroy()
	}
	mut exp502 := new_exporter_with_config(Config{
		limits:        Limits{
			max_queue_bytes: 4096
			max_batch_bytes: 2048
			max_reply_bytes: 512
			max_attempts:    2
		}
		service_name:  's502'
		retry_base_ms: 10
		retry_max_ms:  50
		jitter_seed:   7
		sleep_fn:      virtual_sleep_cb
		sleep_data:    &rec502
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt502
	}) or { panic(err) }
	defer {
		exp502.destroy()
	}
	ls502 := exp502.log_sink() or { panic(err) }
	ls502.write(make_test_log('m502', 'sc', 1_735_689_600, .err, []observe.AttrView{})) or {
		panic(err)
	}
	rep502 := exp502.drain(mut root) or { panic(err) }
	assert mt502.calls == 2
	assert rep502.unknown_outcome == 1
	assert rep502.rejected == 0

	// 3. Expired deadline at drain() entry returns err_deadline_exceeded with 0 transport calls.
	mut dl_ctx, mut dl_cancel := bctx.with_timeout_bounded(mut root, time.second, 4, 4) or {
		panic(err)
	}
	defer {
		dl_cancel.close()
		dl_ctx.destroy()
	}
	mc.advance(2 * time.second) or { panic(err) }
	if _ := exp502.drain(mut dl_ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_deadline_exceeded
		errors.destroy_error(err)
	}

	// 4. Mid-drain ctx cancellation on retryable 503 parks batch cleanly with 0 leaks.
	mut bg2 := bctx.background()
	mut cctx, mut ccancel := bctx.with_cancel_bounded(mut bg2, 4, 4) or { panic(err) }
	defer {
		ccancel.close()
		cctx.destroy()
	}
	mut mc_st := MidCancelState{
		cancel: &ccancel
		status: 503
	}
	mut exp_mc := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name: 'mid-cancel'
	}, TransportRef{
		send_fn:   mid_cancel_send_cb
		user_data: &mc_st
	}) or { panic(err) }
	defer {
		exp_mc.destroy()
	}
	ls_mc := exp_mc.log_sink() or { panic(err) }
	ls_mc.write(make_test_log('mc', 'sc', 1_735_689_600, .info, []observe.AttrView{})) or {
		panic(err)
	}
	rep_mc := exp_mc.drain(mut cctx) or { panic(err) }
	assert mc_st.calls == 1
	assert rep_mc.retry_deferred
	assert rep_mc.pending_records == 1

	// 5. Re-entrant destroy() from send_fn returning retryable 503 (0 UAF, 0 leaks).
	mut rr1 := &ReentrantRetryState{
		destroy_in_slp: false
	}
	defer {
		unsafe { free(rr1) }
	}
	rr1.exp = new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name: 'rr-503'
	}, TransportRef{
		send_fn:   reentrant_503_send_cb
		user_data: voidptr(rr1)
	}) or { panic(err) }
	ls_rr1 := rr1.exp.log_sink() or { panic(err) }
	ls_rr1.write(make_test_log('rr1', 'sc', 1_735_689_600, .info, []observe.AttrView{})) or {
		panic(err)
	}
	rep_rr1 := rr1.exp.drain(mut bg2) or { panic(err) }
	assert rr1.send_calls == 1
	assert rep_rr1.pending_records == 1
	assert rr1.exp.is_closed()
	rr1.exp.destroy()

	// 6. Re-entrant destroy() from inside sleep_fn (0 UAF, 0 leaks).
	mut rr2 := &ReentrantRetryState{
		destroy_in_slp: true
	}
	defer {
		unsafe { free(rr2) }
	}
	rr2.exp = new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name: 'rr-slp'
		sleep_fn:     reentrant_destroy_sleep_cb
		sleep_data:   voidptr(rr2)
	}, TransportRef{
		send_fn:   reentrant_503_send_cb
		user_data: voidptr(rr2)
	}) or { panic(err) }
	ls_rr2 := rr2.exp.log_sink() or { panic(err) }
	ls_rr2.write(make_test_log('rr2', 'sc', 1_735_689_600, .info, []observe.AttrView{})) or {
		panic(err)
	}
	rep_rr2 := rr2.exp.drain(mut bg2) or { panic(err) }
	assert rr2.send_calls == 1
	assert rr2.sleep_calls == 1
	assert rep_rr2.retry_deferred
	assert rr2.exp.is_closed()
	rr2.exp.destroy()

	// 7. Concurrent close() while drainer is inside OS-clock retry wait exits cleanly (0 race, 0 leak).
	mut cw := &CloseWaitState{
		mtx: sync.new_mutex()
	}
	defer {
		cw.exp.destroy()
		cw.mtx.destroy()
		unsafe {
			free(cw.mtx)
			free(cw)
		}
	}
	cw.exp = new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name: 'close-wait'
	}, TransportRef{
		send_fn:   close_wait_503_send_cb
		user_data: voidptr(cw)
	}) or { panic(err) }
	ls_cw := cw.exp.log_sink() or { panic(err) }
	ls_cw.write(make_test_log('cw', 'sc', 1_735_689_600, .info, []observe.AttrView{})) or {
		panic(err)
	}
	t_cw := spawn close_wait_drain_worker(cw)
	mut cw_waited := 0
	for cw_waited < 20000 {
		if cw.exp.report().retry_bytes > 0 {
			break
		}
		time.sleep(200 * time.microsecond)
		cw_waited++
	}
	assert cw_waited < 20000
	cw.exp.close()
	t_cw.wait()
	assert cw.exp.is_closed()
	assert cw.exp.report().pending_records == 1
}

struct MalformedReplyTransport {
mut:
	calls          int
	body_len       int
	raw_body_bytes u64
	reply_body     []u8
}

fn (mut m MalformedReplyTransport) destroy() {
	if m.reply_body.cap > 0 {
		unsafe { m.reply_body.free() }
	}
}

fn malformed_reply_send_cb(user_data voidptr, _ RequestView, mut reply_buf []u8, mut _ bctx.Context) !HttpReply {
	mut m := unsafe { &MalformedReplyTransport(user_data) }
	m.calls++
	if m.reply_body.len > 0 && m.reply_body.len <= reply_buf.len {
		unsafe { vmemcpy(reply_buf.data, m.reply_body.data, m.reply_body.len) }
	}
	return HttpReply{
		status_code:    200
		content_type:   protobuf_content_type
		body_len:       m.body_len
		raw_body_bytes: m.raw_body_bytes
	}
}

fn test_malformed_200_replies_and_near_max_u64_retry_timing() {
	// 1. Negative body_len, body_len > reply_buf.len, in-cap raw_body_bytes truncation mismatch,
	// and partial_success.rejected > batch_count all fail closed as unknown_outcome with 0 retries.
	mut ps_overflow := encode_partial_success_reply(5, 'more than batch')
	defer {
		unsafe { ps_overflow.free() }
	}
	mut body_4 := [u8(0x0a), 0x02, 0x08, 0x00]
	defer {
		unsafe { body_4.free() }
	}

	for mode := 0; mode < 4; mode++ {
		mut mt := MalformedReplyTransport{}
		if mode == 0 {
			mt.body_len = -1
		} else if mode == 1 {
			mt.body_len = 9999
		} else if mode == 2 {
			mt.body_len = 4
			mt.raw_body_bytes = 10 // in-cap mismatch (<= 512) -> truncated reply
			mt.reply_body = []u8{len: 4}
			unsafe { vmemcpy(mt.reply_body.data, body_4.data, 4) }
		} else {
			mt.body_len = ps_overflow.len
			mt.reply_body = []u8{len: ps_overflow.len}
			unsafe { vmemcpy(mt.reply_body.data, ps_overflow.data, ps_overflow.len) }
		}
		mut exp := new_exporter_with_config(Config{
			limits:       Limits{
				max_queue_bytes: 8192
				max_batch_bytes: 4096
				max_reply_bytes: 512
				max_attempts:    3
			}
			service_name: 'malformed-200'
		}, TransportRef{
			send_fn:   malformed_reply_send_cb
			user_data: &mt
		}) or { panic(err) }
		ls := exp.log_sink() or { panic(err) }
		ls.write(make_test_log('r1', 'sc', 1_735_689_600, .info, []observe.AttrView{})) or {
			panic(err)
		}
		ls.write(make_test_log('r2', 'sc', 1_735_689_601, .info, []observe.AttrView{})) or {
			panic(err)
		}
		mut bg := bctx.background()
		rep := exp.drain(mut bg) or { panic(err) }
		assert mt.calls == 1
		assert rep.sent == 0
		assert rep.unknown_outcome == 2
		assert rep.reserved_bytes == 0
		exp.destroy()
		mt.destroy()
	}

	// 2. Exact u64 boundary: ManualClock at max_u64 - 5s with Retry-After: 5 succeeds after exact 5s advance.
	wall := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 0, .manual) or { panic(err) }
	mut mc_exact := bclock.new_manual_clock(wall, max_u64 - u64(5_000_000_000)) or { panic(err) }
	defer {
		mc_exact.destroy()
	}
	mut mt_exact := new_mock_transport(2)
	defer {
		mt_exact.destroy()
	}
	mt_exact.status_seq = [429, 200]
	mt_exact.retry_after_seq = ['5', '']
	mut exp_exact := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name: 'u64-exact'
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt_exact
	}) or { panic(err) }
	defer {
		exp_exact.destroy()
	}
	ls_exact := exp_exact.log_sink() or { panic(err) }
	ls_exact.write(make_test_log('ex', 'sc', 1_735_689_600, .info, []observe.AttrView{})) or {
		panic(err)
	}
	mut ctx_exact := bctx.background_with_clock(mc_exact.monotonic_source() or { panic(err) }) or {
		panic(err)
	}
	r_ex1 := exp_exact.drain(mut ctx_exact) or { panic(err) }
	assert r_ex1.retry_deferred
	assert r_ex1.next_retry_delay_ns == 5_000_000_000
	mc_exact.advance(5 * time.second) or { panic(err) }
	r_ex2 := exp_exact.drain(mut ctx_exact) or { panic(err) }
	assert !r_ex2.retry_deferred
	assert r_ex2.sent == 1

	// 3. Near max_u64 overflow boundary: ManualClock at max_u64 - 1 with Retry-After: 1s.
	// Advancing 1ns to max_u64 MUST NOT shorten the 1s delay (stays deferred with 999_999_999 ns remaining!).
	mut mc_near := bclock.new_manual_clock(wall, max_u64 - u64(1)) or { panic(err) }
	defer {
		mc_near.destroy()
	}
	mut mt_near := new_mock_transport(2)
	defer {
		mt_near.destroy()
	}
	mt_near.status_seq = [429, 200]
	mt_near.retry_after_seq = ['1', '']
	mut exp_near := new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    3
		}
		service_name: 'u64-near'
	}, TransportRef{
		send_fn:   mock_send_cb
		user_data: &mt_near
	}) or { panic(err) }
	defer {
		exp_near.destroy()
	}
	ls_near := exp_near.log_sink() or { panic(err) }
	ls_near.write(make_test_log('nr', 'sc', 1_735_689_600, .info, []observe.AttrView{})) or {
		panic(err)
	}
	mut ctx_near := bctx.background_with_clock(mc_near.monotonic_source() or { panic(err) }) or {
		panic(err)
	}
	r_nr1 := exp_near.drain(mut ctx_near) or { panic(err) }
	assert mt_near.calls == 1
	assert r_nr1.retry_deferred
	assert r_nr1.next_retry_delay_ns == 1_000_000_000
	mc_near.advance(time.nanosecond) or { panic(err) }
	r_nr2 := exp_near.drain(mut ctx_near) or { panic(err) }
	assert mt_near.calls == 1 // NEVER retries early at max_u64!
	assert r_nr2.retry_deferred
	assert r_nr2.next_retry_delay_ns == 999_999_999
}

struct CloseDestroyRaceState {
mut:
	exp            Exporter
	closer_handle  Exporter
	mtx            &sync.Mutex = unsafe { nil }
	in_send        bool
	closer_started bool
	closer_done    bool
}

fn close_destroy_race_send_cb(user_data voidptr, _ RequestView, mut _ []u8, mut _ bctx.Context) !HttpReply {
	mut st := unsafe { &CloseDestroyRaceState(user_data) }
	st.mtx.lock()
	st.in_send = true
	st.mtx.unlock()

	// Wait until the concurrent closer thread has entered close() (setting st.closed = true and active_closers++).
	mut waited := 0
	for waited < 20000 {
		if st.exp.is_closed() {
			break
		}
		time.sleep(100 * time.microsecond)
		waited++
	}
	assert waited < 20000
	// Invoke destroy() re-entrantly while the other thread is blocked inside close().
	st.exp.destroy()
	return HttpReply{
		status_code:  200
		content_type: protobuf_content_type
		body_len:     0
	}
}

fn concurrent_closer_worker(st &CloseDestroyRaceState) {
	mut s := unsafe { &CloseDestroyRaceState(st) }
	mut waited := 0
	for waited < 20000 {
		s.mtx.lock()
		ready := s.in_send
		s.mtx.unlock()
		if ready {
			break
		}
		time.sleep(100 * time.microsecond)
		waited++
	}
	assert waited < 20000
	s.mtx.lock()
	s.closer_started = true
	s.mtx.unlock()
	s.closer_handle.close()
	s.mtx.lock()
	s.closer_done = true
	s.mtx.unlock()
}

fn test_concurrent_close_waiter_with_reentrant_destroy_quiescence() {
	mut st := &CloseDestroyRaceState{
		mtx: sync.new_mutex()
	}
	defer {
		st.mtx.destroy()
		unsafe {
			free(st.mtx)
			free(st)
		}
	}
	st.exp = new_exporter_with_config(Config{
		limits:       Limits{
			max_queue_bytes: 8192
			max_batch_bytes: 4096
			max_reply_bytes: 512
			max_attempts:    2
		}
		service_name: 'close-destroy-quiesce'
	}, TransportRef{
		send_fn:   close_destroy_race_send_cb
		user_data: voidptr(st)
	}) or { panic(err) }
	st.closer_handle = st.exp

	ls := st.exp.log_sink() or { panic(err) }
	ls.write(make_test_log('cd', 'sc', 1_735_689_600, .info, []observe.AttrView{})) or {
		panic(err)
	}
	t_close := spawn concurrent_closer_worker(st)
	mut bg := bctx.background()
	rep := st.exp.drain(mut bg) or { panic(err) }
	t_close.wait()

	assert rep.sent == 1
	assert st.closer_started
	assert st.closer_done
	assert st.exp.is_closed()
}
