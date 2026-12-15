module main

import base.clock as bclock
import base.context as bctx
import base.errors
import codec
import codec.compress
import drift_v
import observe
import observe.logs
import observe.traces
import otlphttp
import time
import x.json2

struct DriftMockTransport {
mut:
	calls            int
	status_seq       []int
	retry_after_seq  []string
	reply_body       []u8
	content_encoding string
	trace_body       []u8
	log_body         []u8
}

fn (mut m DriftMockTransport) destroy() {
	if m.status_seq.cap > 0 {
		unsafe { m.status_seq.free() }
	}
	if m.retry_after_seq.cap > 0 {
		unsafe { (&array(&m.retry_after_seq)).free() }
	}
	if m.reply_body.cap > 0 {
		unsafe { m.reply_body.free() }
	}
	if m.trace_body.cap > 0 {
		unsafe { m.trace_body.free() }
	}
	if m.log_body.cap > 0 {
		unsafe { m.log_body.free() }
	}
}

fn drift_send_cb(user_data voidptr, req otlphttp.RequestView, mut reply_buf []u8, mut _ bctx.Context) !otlphttp.HttpReply {
	mut m := unsafe { &DriftMockTransport(user_data) }
	idx := m.calls
	m.calls++
	if req.path == '/v1/traces' && m.trace_body.len == 0 && req.body.len > 0 {
		m.trace_body = []u8{len: req.body.len}
		unsafe { vmemcpy(m.trace_body.data, req.body.data, req.body.len) }
	} else if req.path == '/v1/logs' && m.log_body.len == 0 && req.body.len > 0 {
		m.log_body = []u8{len: req.body.len}
		unsafe { vmemcpy(m.log_body.data, req.body.data, req.body.len) }
	}
	status := if idx < m.status_seq.len {
		m.status_seq[idx]
	} else if m.status_seq.len > 0 {
		m.status_seq[m.status_seq.len - 1]
	} else {
		200
	}
	ra := if idx < m.retry_after_seq.len { m.retry_after_seq[idx] } else { '' }
	mut copy_len := 0
	if status == 200 && m.reply_body.len > 0 {
		copy_len = if m.reply_body.len <= reply_buf.len { m.reply_body.len } else { reply_buf.len }
		if copy_len > 0 {
			unsafe { vmemcpy(reply_buf.data, m.reply_body.data, copy_len) }
		}
	}
	return otlphttp.HttpReply{
		status_code:      status
		content_type:     otlphttp.protobuf_content_type
		content_encoding: m.content_encoding
		retry_after:      ra
		body_len:         copy_len
	}
}

struct DriftSleepRec {
mut:
	mc         &bclock.ManualClock = unsafe { nil }
	last_delay u64
	calls      int
}

fn drift_sleep_cb(user_data voidptr, delay_ns u64, mut _ bctx.Context) ! {
	mut r := unsafe { &DriftSleepRec(user_data) }
	r.last_delay = delay_ns
	r.calls++
	r.mc.advance(time.Duration(i64(delay_ns)))!
}

fn make_drift_span(idx u8) traces.SpanView {
	mut raw_tid := [16]u8{}
	raw_tid[0] = 0x4b
	raw_tid[15] = idx
	mut raw_sid := [8]u8{}
	raw_sid[0] = 0x0f
	raw_sid[7] = idx
	tid := observe.trace_id_from_bytes(raw_tid) or { panic(err) }
	sid := observe.span_id_from_bytes(raw_sid) or { panic(err) }
	tc := observe.new_trace_context(tid, sid, observe.trace_flags(0x01), false) or { panic(err) }
	t0 := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 9, .manual) or { panic(err) }
	t1 := bclock.new_timestamp(1_735_689_601, 0, 0, .utc_z, 9, .manual) or { panic(err) }
	return traces.SpanView{
		scope_name: 'drift.scope'
		name:       'op'
		kind:       .server
		trace_ctx:  tc
		start_time: t0
		end_time:   t1
		status:     .ok
	}
}

fn encode_drift_partial_success(rejected i64) []u8 {
	lim := codec.Limits{
		max_frame_bytes:   64
		max_nesting_depth: 8
		max_elements:      16
		max_string_bytes:  64
	}
	mut inner := []u8{len: 32}
	mut wi := codec.new_writer_into(mut inner, .little, lim) or { panic(err) }
	wi.write_uvarint(0x08) or { panic(err) } // field 1 varint
	wi.write_uvarint(u64(rejected)) or { panic(err) }
	ilen := wi.written_len()
	mut outer := []u8{len: 32}
	mut wo := codec.new_writer_into(mut outer, .little, lim) or { panic(err) }
	wo.write_uvarint(0x0a) or { panic(err) } // field 1 length-delimited
	wo.write_uvarint(u64(ilen)) or { panic(err) }
	wo.write_bytes(inner[..ilen]) or { panic(err) }
	olen := wo.written_len()
	mut exact := []u8{len: olen}
	unsafe {
		vmemcpy(exact.data, outer.data, olen)
		inner.free()
		outer.free()
	}
	return exact
}

fn contains_bytes(haystack []u8, needle []u8) bool {
	if needle.len == 0 || needle.len > haystack.len {
		return false
	}
	limit := haystack.len - needle.len
	for i := 0; i <= limit; i++ {
		mut ok := true
		for j := 0; j < needle.len; j++ {
			if haystack[i + j] != needle[j] {
				ok = false
				break
			}
		}
		if ok {
			return true
		}
	}
	return false
}

fn contains_ascii(haystack []u8, needle string) bool {
	raw := unsafe { needle.str.vbytes(needle.len) }
	return contains_bytes(haystack, raw)
}

fn run_otlphttp_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut int_tert := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''

	match op {
		'config_zero_limits' {
			mut mt := DriftMockTransport{}
			defer {
				mt.destroy()
			}
			if mut e := otlphttp.new_exporter(otlphttp.Limits{}, otlphttp.TransportRef{
				send_fn:   drift_send_cb
				user_data: &mt
			})
			{
				e.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'config_nil_transport' {
			l := otlphttp.Limits{
				max_queue_bytes: 4096
				max_batch_bytes: 2048
				max_reply_bytes: 512
				max_attempts:    2
			}
			if mut e := otlphttp.new_exporter(l, otlphttp.TransportRef{}) {
				e.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'config_missing_resource' {
			mut mt := DriftMockTransport{}
			defer {
				mt.destroy()
			}
			l := otlphttp.Limits{
				max_queue_bytes: 4096
				max_batch_bytes: 2048
				max_reply_bytes: 512
				max_attempts:    2
			}
			if mut e := otlphttp.new_exporter_with_config(otlphttp.Config{
				limits: l
			}, otlphttp.TransportRef{
				send_fn:   drift_send_cb
				user_data: &mt
			})
			{
				e.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'oversized_record' {
			lim := u64(ctx.when_int(case_id, 'int_limit')!)
			sz := int(ctx.when_int(case_id, 'int_input')!)
			mut mt := DriftMockTransport{}
			defer {
				mt.destroy()
			}
			mut exp := otlphttp.new_exporter_with_config(otlphttp.Config{
				limits:       otlphttp.Limits{
					max_queue_bytes: lim * 2
					max_batch_bytes: lim
					max_reply_bytes: 512
					max_attempts:    1
				}
				service_name: 'ov'
			}, otlphttp.TransportRef{
				send_fn:   drift_send_cb
				user_data: &mt
			})!
			defer {
				exp.destroy()
			}
			ls := exp.log_sink()!
			ts := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 9, .manual)!
			mut big := []u8{len: sz, init: `X`}
			defer {
				unsafe { big.free() }
			}
			big_s := unsafe { tos(big.data, big.len) }
			if _ := ls.write(logs.LogRecordView{
				timestamp: ts
				level:     .info
				target:    't'
				message:   big_s
			})
			{
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			rep := exp.report()
			int_out = i64(rep.rejected)
			int_sec = i64(rep.reserved_bytes)
		}
		'queue_full_drop_newest' {
			qcap := u64(ctx.when_int(case_id, 'int_limit')!)
			total := int(ctx.when_int(case_id, 'int_input')!)
			mut mt := DriftMockTransport{}
			defer {
				mt.destroy()
			}
			mut exp := otlphttp.new_exporter_with_config(otlphttp.Config{
				limits:       otlphttp.Limits{
					max_queue_bytes: qcap
					max_batch_bytes: qcap
					max_reply_bytes: 512
					max_attempts:    1
				}
				service_name: 'qcap'
			}, otlphttp.TransportRef{
				send_fn:   drift_send_cb
				user_data: &mt
			})!
			defer {
				exp.destroy()
			}
			ls := exp.log_sink()!
			ts := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 9, .manual)!
			mut dropped := u64(0)
			for i := 0; i < total; i++ {
				if _ := ls.write(logs.LogRecordView{
					timestamp: ts
					level:     .info
					target:    't'
					message:   'payload-0123456789-abcdef'
				})
				{
				} else {
					if errors.code_of(err) == otlphttp.err_queue_full {
						dropped++
					}
					errors.destroy_error(err)
				}
			}
			mut dctx := bctx.background()
			rep := exp.drain(mut dctx)!
			bool_out = rep.peak_reserved_bytes <= qcap && dropped > 0
			bool_sec = rep.sent + rep.dropped_local == u64(total) && rep.reserved_bytes == 0
		}
		'http_200_partial_success' {
			n_spans := int(ctx.when_int(case_id, 'int_input')!)
			n_rej := ctx.when_int(case_id, 'int_extra')!
			mut mt := DriftMockTransport{}
			defer {
				mt.destroy()
			}
			mt.reply_body = encode_drift_partial_success(n_rej)
			mut exp := otlphttp.new_exporter_with_config(otlphttp.Config{
				limits:       otlphttp.Limits{
					max_queue_bytes: 16384
					max_batch_bytes: 8192
					max_reply_bytes: 512
					max_attempts:    5
				}
				service_name: 'ps'
			}, otlphttp.TransportRef{
				send_fn:   drift_send_cb
				user_data: &mt
			})!
			defer {
				exp.destroy()
			}
			ss := exp.span_sink()!
			for i := 0; i < n_spans; i++ {
				ss.write(make_drift_span(u8(i + 1)))!
			}
			mut dctx := bctx.background()
			rep := exp.drain(mut dctx)!
			int_out = i64(rep.sent)
			int_sec = i64(rep.rejected)
			int_tert = i64(mt.calls)
		}
		'http_400_stop' {
			n_spans := int(ctx.when_int(case_id, 'int_input')!)
			mut mt := DriftMockTransport{}
			defer {
				mt.destroy()
			}
			mt.status_seq = [400]
			mut exp := otlphttp.new_exporter_with_config(otlphttp.Config{
				limits:       otlphttp.Limits{
					max_queue_bytes: 8192
					max_batch_bytes: 4096
					max_reply_bytes: 512
					max_attempts:    5
				}
				service_name: 's400'
			}, otlphttp.TransportRef{
				send_fn:   drift_send_cb
				user_data: &mt
			})!
			defer {
				exp.destroy()
			}
			ss := exp.span_sink()!
			for i := 0; i < n_spans; i++ {
				ss.write(make_drift_span(u8(i + 1)))!
			}
			mut dctx := bctx.background()
			rep := exp.drain(mut dctx)!
			int_out = i64(rep.sent)
			int_sec = i64(rep.rejected)
			int_tert = i64(mt.calls)
		}
		'http_429_retry_after' {
			ra_val := ctx.when_str(case_id, 'text_arg')!
			timeout_s := ctx.when_int(case_id, 'int_limit')!
			wall := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 0, .manual)!
			mut mc := bclock.new_manual_clock(wall, 1_000_000_000)!
			defer {
				mc.destroy()
			}
			clk := observe.manual_clock_ref(mc)!
			mono := mc.monotonic_source()!
			mut srec := DriftSleepRec{
				mc: &mc
			}
			mut mt := DriftMockTransport{}
			defer {
				mt.destroy()
			}
			mt.status_seq = [429, 200]
			mt.retry_after_seq = [ra_val, '']
			mut exp := otlphttp.new_exporter_with_config(otlphttp.Config{
				limits:       otlphttp.Limits{
					max_queue_bytes: 8192
					max_batch_bytes: 4096
					max_reply_bytes: 512
					max_attempts:    3
				}
				service_name: 's429'
				clock:        clk
				sleep_fn:     drift_sleep_cb
				sleep_data:   &srec
			}, otlphttp.TransportRef{
				send_fn:   drift_send_cb
				user_data: &mt
			})!
			defer {
				exp.destroy()
			}
			ss := exp.span_sink()!
			ss.write(make_drift_span(1))!
			mut root := bctx.background_with_clock(mono)!
			mut dctx, mut cancel := bctx.with_timeout_bounded(mut root, time.Duration(timeout_s) * time.second,
				4, 4)!
			defer {
				cancel.close()
				dctx.destroy()
			}
			rep := exp.drain(mut dctx)!
			int_out = i64(rep.sent)
			int_sec = i64(mt.calls)
			int_tert = if rep.retry_deferred {
				i64(rep.next_retry_delay_ns)
			} else {
				i64(srec.last_delay)
			}
			bool_out = rep.retry_deferred
		}
		'retry_after_imf' {
			good_hdr := ctx.when_str(case_id, 'text_arg')!
			bad_hdr := ctx.when_str(case_id, 'text_extra')!
			now_sec := ctx.when_int(case_id, 'int_input')!
			ns := otlphttp.parse_retry_after_ns(good_hdr, now_sec)!
			int_out = i64(ns)
			if _ := otlphttp.parse_retry_after_ns(bad_hdr, now_sec) {
				bool_out = false
			} else {
				bool_out = errors.code_of(err) == otlphttp.err_invalid_retry_after
				errors.destroy_error(err)
			}
		}
		'reply_anti_bomb' {
			cap_b := u64(ctx.when_int(case_id, 'int_limit')!)
			mut plain := []u8{len: 65536}
			defer {
				unsafe { plain.free() }
			}
			enc_lim := compress.Limits{
				max_input_bytes:       131072
				max_output_bytes:      131072
				max_expansion_ratio:   1000
				min_ratio_check_bytes: 131072
				max_memory_bytes:      262144
				max_dictionary_bytes:  1
			}
			mut gz := compress.encode(plain, .gzip, .balanced, enc_lim)!
			defer {
				gz.destroy()
			}
			mut mt1 := DriftMockTransport{}
			defer {
				mt1.destroy()
			}
			mt1.content_encoding = 'gzip'
			mt1.reply_body = []u8{len: gz.len()}
			unsafe { vmemcpy(mt1.reply_body.data, gz.bytes().data, gz.len()) }
			mut exp1 := otlphttp.new_exporter_with_config(otlphttp.Config{
				limits:              otlphttp.Limits{
					max_queue_bytes: 8192
					max_batch_bytes: 4096
					max_reply_bytes: cap_b
					max_attempts:    3
				}
				service_name:        'bomb'
				max_reply_raw_bytes: cap_b
			}, otlphttp.TransportRef{
				send_fn:   drift_send_cb
				user_data: &mt1
			})!
			defer {
				exp1.destroy()
			}
			ls1 := exp1.log_sink()!
			ts := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 9, .manual)!
			ls1.write(logs.LogRecordView{
				timestamp: ts
				level:     .info
				target:    't'
				message:   'x'
			})!
			mut dctx := bctx.background()
			rep1 := exp1.drain(mut dctx)!

			mut mt2 := DriftMockTransport{}
			defer {
				mt2.destroy()
			}
			mt2.content_encoding = 'br'
			mut exp2 := otlphttp.new_exporter_with_config(otlphttp.Config{
				limits:       otlphttp.Limits{
					max_queue_bytes: 8192
					max_batch_bytes: 4096
					max_reply_bytes: cap_b
					max_attempts:    3
				}
				service_name: 'br'
			}, otlphttp.TransportRef{
				send_fn:   drift_send_cb
				user_data: &mt2
			})!
			defer {
				exp2.destroy()
			}
			ls2 := exp2.log_sink()!
			ls2.write(logs.LogRecordView{
				timestamp: ts
				level:     .info
				target:    't'
				message:   'y'
			})!
			rep2 := exp2.drain(mut dctx)!
			int_out = i64(rep1.unknown_outcome)
			int_sec = i64(mt1.calls)
			bool_out = rep2.unknown_outcome == 1 && mt2.calls == 1
		}
		'trace_log_correlate_redact' {
			secret := ctx.when_str(case_id, 'text_arg')!
			wall := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 9, .manual)!
			mut mc := bclock.new_manual_clock(wall, 1_000)!
			defer {
				mc.destroy()
			}
			clk := observe.manual_clock_ref(mc)!
			mut id_gen := observe.new_id_generator(77)!
			defer {
				id_gen.destroy()
			}
			mut keys := ['token', 'password', 'secret']
			defer {
				unsafe { (&array(&keys)).free() }
			}
			mut red := observe.new_redactor(observe.RedactionConfig{
				policy:          errors.RedactionPolicy{
					sensitive_keys: keys
					replacement:    '[REDACTED]'
				}
				max_key_bytes:   64
				max_value_bytes: 256
				max_input_bytes: 1024
				value_overflow:  .truncate
			})!
			defer {
				red.destroy()
			}
			mut mt := DriftMockTransport{}
			defer {
				mt.destroy()
			}
			mut exp := otlphttp.new_exporter_with_config(otlphttp.Config{
				limits:       otlphttp.Limits{
					max_queue_bytes: 16384
					max_batch_bytes: 8192
					max_reply_bytes: 1024
					max_attempts:    1
				}
				service_name: 'corr'
				clock:        clk
			}, otlphttp.TransportRef{
				send_fn:   drift_send_cb
				user_data: &mt
			})!
			defer {
				exp.destroy()
			}
			mut tr := traces.new_tracer(traces.TracerConfig{
				scope_name:          'corr.scope'
				sampler:             traces.SamplerConfig{
					kind: .always_on
				}
				max_attrs_per_span:  8
				max_events_per_span: 2
				max_attrs_per_event: 2
				max_name_bytes:      64
				overflow:            .truncate
				redactor:            red.ref()!
				clock:               clk
				id_gen:              id_gen.ref()!
				sink:                exp.span_sink()!
			})!
			defer {
				tr.destroy()
			}
			mut lg := logs.new_logger(logs.LoggerConfig{
				target:            'corr.scope'
				min_level:         .info
				max_attrs:         8
				max_message_bytes: 128
				overflow:          .truncate
				redactor:          red.ref()!
				clock:             clk
				sink:              exp.log_sink()!
			})!
			defer {
				lg.destroy()
			}
			mut sp := tr.start_span('handle', .server)!
			defer {
				sp.destroy()
			}
			sp.set_attr(observe.attr_str('api_token', secret))!
			tc := sp.context()
			mut lattrs := [observe.attr_str('user_password', secret)]
			defer {
				unsafe { lattrs.free() }
			}
			lg.emit_with_trace(.info, tc, 'handled', lattrs)!
			sp.end()!
			mut dctx := bctx.background()
			rep := exp.drain(mut dctx)!
			tid_arr := tc.trace_id().raw_bytes()
			sid_arr := tc.span_id().raw_bytes()
			mut tid_b := []u8{len: 16}
			mut sid_b := []u8{len: 8}
			defer {
				unsafe {
					tid_b.free()
					sid_b.free()
				}
			}
			for i := 0; i < 16; i++ {
				tid_b[i] = tid_arr[i]
			}
			for i := 0; i < 8; i++ {
				sid_b[i] = sid_arr[i]
			}
			bool_out = contains_bytes(mt.trace_body, tid_b) && contains_bytes(mt.trace_body, sid_b)
				&& contains_bytes(mt.log_body, tid_b) && contains_bytes(mt.log_body, sid_b)
			bool_sec = !contains_ascii(mt.trace_body, secret) && !contains_ascii(mt.log_body, secret)
				&& contains_ascii(mt.trace_body, '[REDACTED]')
				&& contains_ascii(mt.log_body, '[REDACTED]')
			int_out = i64(rep.sent)
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['int_tertiary'] = json2.Any(int_tert)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['text_output'] = json2.Any(text_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			obs.free()
			if err_code != '' {
				err_code.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn test_otlphttp_core_contract() ! {
	cases := [
		'config-zero-limits-rejected',
		'config-nil-transport-rejected',
		'config-missing-resource-rejected',
		'record-oversized-rejected-before-queue',
		'queue-full-drops-newest-respects-cap',
		'http-200-partial-success-zero-retries',
		'http-400-bad-request-stops-immediately',
		'http-429-retry-after-honoured-within-deadline',
		'http-429-retry-after-exceeds-deadline-stops-early',
		'retry-after-imf-fixdate-parsed-and-weekday-checked',
		'reply-gzip-bomb-and-unsupported-encoding-rejected',
		'trace-log-correlation-and-secret-redaction',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'otlphttp-core'
		test:     'tools.drift.tests.otlphttp_core_drift_test#test_otlphttp_core_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_otlphttp_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
