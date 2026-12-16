module otlphttp

import base.clock as bclock
import base.errors
import codec
import codec.compress
import math
import observe
import observe.logs
import observe.traces

fn checked_add_u64(a u64, b u64) !u64 {
	if b > max_u64 - a {
		return errors.new_literal(err_encode_failed, .limit_exceeded, 'u64 wire size overflow')
	}
	return a + b
}

fn uvarint_wire_len(v u64) u64 {
	mut tmp := v
	mut n := u64(1)
	for tmp >= 0x80 {
		tmp >>= 7
		n++
	}
	return n
}

fn proto_tag(field_num u32, wire_type u8) u64 {
	return (u64(field_num) << 3) | u64(wire_type & 0x07)
}

fn tag_wire_len(field_num u32) u64 {
	return uvarint_wire_len(u64(field_num) << 3)
}

fn len_delimited_field_len(field_num u32, payload_len u64) !u64 {
	a := checked_add_u64(tag_wire_len(field_num), uvarint_wire_len(payload_len))!
	return checked_add_u64(a, payload_len)
}

fn format_u64_decimal_buf(v u64, mut dst [20]u8) int {
	if v == 0 {
		dst[0] = `0`
		return 1
	}
	mut rev := [20]u8{}
	mut n := 0
	mut cur := v
	for cur > 0 {
		rev[n] = u8(`0` + (cur % 10))
		cur /= 10
		n++
	}
	for i := 0; i < n; i++ {
		dst[i] = rev[n - 1 - i]
	}
	return n
}

fn timestamp_to_unix_nano(ts bclock.Timestamp) !u64 {
	if !ts.is_valid() {
		return errors.new_literal(err_invalid_record, .invalid_input, 'invalid timestamp in telemetry record')
	}
	sec := ts.unix_seconds()
	nsec := ts.nanoseconds()
	if sec < 0 || nsec < 0 || nsec > 999_999_999 {
		return errors.new_literal(err_invalid_record, .invalid_input, 'timestamp out of unsigned OTLP unix nano range')
	}
	max_sec := max_u64 / u64(1_000_000_000)
	if u64(sec) > max_sec {
		return errors.new_literal(err_invalid_record, .invalid_input, 'timestamp overflows u64 unix nanoseconds')
	}
	base_ns := u64(sec) * u64(1_000_000_000)
	if u64(nsec) > max_u64 - base_ns {
		return errors.new_literal(err_invalid_record, .invalid_input, 'timestamp nanoseconds overflow u64')
	}
	return base_ns + u64(nsec)
}

fn span_kind_to_otlp(k traces.SpanKind) u64 {
	return match k {
		.unset { u64(0) }
		.internal { u64(1) }
		.server { u64(2) }
		.client { u64(3) }
		.producer { u64(4) }
		.consumer { u64(5) }
	}
}

fn span_status_to_otlp(s traces.SpanStatus) u64 {
	return match s {
		.unset { u64(0) }
		.ok { u64(1) }
		.err { u64(2) }
	}
}

fn log_level_to_otlp_severity(l logs.Level) u64 {
	return match l {
		.unset { u64(0) }
		.trace { u64(1) }
		.debug { u64(5) }
		.info { u64(9) }
		.warn { u64(13) }
		.err { u64(17) }
		.fatal { u64(21) }
	}
}

fn redacted_text_of(av observe.AttrView) string {
	if av.str_val.len > 0 {
		return av.str_val
	}
	return '[REDACTED]'
}

fn calc_any_value_size(av observe.AttrView) !u64 {
	return match av.kind {
		.unset {
			errors.new_literal(err_invalid_record, .invalid_input, 'unset attribute kind')
		}
		.str_val {
			if !observe.is_valid_utf8(av.str_val) {
				return errors.new_literal(err_invalid_record, .invalid_input, 'invalid UTF-8 in attribute string value')
			}
			len_delimited_field_len(1, u64(av.str_val.len))
		}
		.bool_val {
			u64(2) // tag(2, 0) = 1B + bool varint = 1B
		}
		.int_val {
			checked_add_u64(tag_wire_len(3), uvarint_wire_len(u64(av.int_val)))
		}
		.uint_val {
			if av.uint_val <= u64(max_i64) {
				checked_add_u64(tag_wire_len(3), uvarint_wire_len(av.uint_val))
			} else {
				mut dec := [20]u8{}
				dlen := format_u64_decimal_buf(av.uint_val, mut dec)
				len_delimited_field_len(1, u64(dlen))
			}
		}
		.float_val {
			if math.is_nan(av.float_val) || math.is_inf(av.float_val, 0) {
				return errors.new_literal(err_invalid_record, .invalid_input, 'non-finite float attribute value')
			}
			u64(9) // tag(4, 1) = 1B + fixed64 = 8B
		}
		.redacted {
			txt := redacted_text_of(av)
			if !observe.is_valid_utf8(txt) {
				return errors.new_literal(err_invalid_record, .invalid_input, 'invalid UTF-8 in redacted attribute marker')
			}
			len_delimited_field_len(1, u64(txt.len))
		}
	}
}

fn calc_key_value_size(av observe.AttrView) !u64 {
	if !observe.is_valid_utf8(av.key) {
		return errors.new_literal(err_invalid_record, .invalid_input, 'invalid UTF-8 in attribute key')
	}
	mut total := u64(0)
	if av.key.len > 0 {
		total = checked_add_u64(total, len_delimited_field_len(1, u64(av.key.len))!)!
	}
	val_len := calc_any_value_size(av)!
	total = checked_add_u64(total, len_delimited_field_len(2, val_len)!)!
	return total
}

fn calc_string_kv_size(key string, val string) !u64 {
	mut total := u64(0)
	if key != '' {
		total = checked_add_u64(total, len_delimited_field_len(1, u64(key.len))!)!
	}
	any_len := len_delimited_field_len(1, u64(val.len))!
	total = checked_add_u64(total, len_delimited_field_len(2, any_len)!)!
	return total
}

fn write_string_field(mut w codec.Writer, field_num u32, s string) ! {
	w.write_uvarint(proto_tag(field_num, 2))!
	w.write_uvarint(u64(s.len))!
	if s != '' {
		raw := unsafe { s.str.vbytes(s.len) }
		w.write_bytes(raw)!
	}
}

fn write_bytes_field(mut w codec.Writer, field_num u32, data []u8) ! {
	w.write_uvarint(proto_tag(field_num, 2))!
	w.write_uvarint(u64(data.len))!
	if data.len > 0 {
		w.write_bytes(data)!
	}
}

fn write_varint_field(mut w codec.Writer, field_num u32, v u64) ! {
	w.write_uvarint(proto_tag(field_num, 0))!
	w.write_uvarint(v)!
}

fn write_fixed64_field(mut w codec.Writer, field_num u32, v u64) ! {
	w.write_uvarint(proto_tag(field_num, 1))!
	w.write_u64_le(v)!
}

fn write_fixed32_field(mut w codec.Writer, field_num u32, v u32) ! {
	w.write_uvarint(proto_tag(field_num, 5))!
	w.write_u32_le(v)!
}

fn write_any_value(mut w codec.Writer, av observe.AttrView) ! {
	match av.kind {
		.str_val {
			write_string_field(mut w, 1, av.str_val)!
		}
		.bool_val {
			write_varint_field(mut w, 2, if av.bool_val { u64(1) } else { u64(0) })!
		}
		.int_val {
			write_varint_field(mut w, 3, u64(av.int_val))!
		}
		.uint_val {
			if av.uint_val <= u64(max_i64) {
				write_varint_field(mut w, 3, av.uint_val)!
			} else {
				mut dec := [20]u8{}
				dlen := format_u64_decimal_buf(av.uint_val, mut dec)
				w.write_uvarint(proto_tag(1, 2))!
				w.write_uvarint(u64(dlen))!
				for i := 0; i < dlen; i++ {
					w.write_u8(dec[i])!
				}
			}
		}
		.float_val {
			w.write_uvarint(proto_tag(4, 1))!
			w.write_u64_le(math.f64_bits(av.float_val))!
		}
		.redacted {
			write_string_field(mut w, 1, redacted_text_of(av))!
		}
		.unset {
			return errors.new_literal(err_invalid_record, .invalid_input, 'unset attribute kind')
		}
	}
}

fn write_key_value_field(mut w codec.Writer, field_num u32, av observe.AttrView) ! {
	kv_len := calc_key_value_size(av)!
	w.write_uvarint(proto_tag(field_num, 2))!
	w.write_uvarint(kv_len)!
	if av.key.len > 0 {
		write_string_field(mut w, 1, av.key)!
	}
	val_len := calc_any_value_size(av)!
	w.write_uvarint(proto_tag(2, 2))!
	w.write_uvarint(val_len)!
	write_any_value(mut w, av)!
}

fn write_string_kv_field(mut w codec.Writer, field_num u32, key string, val string) ! {
	kv_len := calc_string_kv_size(key, val)!
	w.write_uvarint(proto_tag(field_num, 2))!
	w.write_uvarint(kv_len)!
	if key != '' {
		write_string_field(mut w, 1, key)!
	}
	any_len := len_delimited_field_len(1, u64(val.len))!
	w.write_uvarint(proto_tag(2, 2))!
	w.write_uvarint(any_len)!
	write_string_field(mut w, 1, val)!
}

fn make_codec_limits(max_bytes u64) codec.Limits {
	bound := if max_bytes == 0 { u64(64) } else { max_bytes }
	return codec.Limits{
		max_frame_bytes:   bound
		max_nesting_depth: 32
		max_string_bytes:  bound
		max_elements:      65536
	}
}

fn encode_resource_wire(service_name string, attrs []ResourceAttr) ![]u8 {
	mut total := u64(0)
	if service_name != '' {
		kv_len := calc_string_kv_size('service.name', service_name)!
		total = checked_add_u64(total, len_delimited_field_len(1, kv_len)!)!
	}
	for i := 0; i < attrs.len; i++ {
		kv_len := calc_string_kv_size(attrs[i].key, attrs[i].value)!
		total = checked_add_u64(total, len_delimited_field_len(1, kv_len)!)!
	}
	if total == 0 {
		return []u8{}
	}
	if total > max_safe_buffer_bytes {
		return errors.new_literal(err_invalid_config, .limit_exceeded, 'resource attributes exceed buffer cap')
	}
	mut buf := []u8{len: int(total)}
	mut ok := false
	defer {
		if !ok {
			unsafe { buf.free() }
		}
	}
	mut w := codec.new_writer_into(mut buf, .little, make_codec_limits(total)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to initialize resource writer')
	}
	if service_name != '' {
		write_string_kv_field(mut w, 1, 'service.name', service_name) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to encode service.name')
		}
	}
	for i := 0; i < attrs.len; i++ {
		write_string_kv_field(mut w, 1, attrs[i].key, attrs[i].value) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to encode resource attribute')
		}
	}
	if w.written_len() != int(total) {
		return errors.new_literal(err_encode_failed, .internal, 'resource wire length mismatch')
	}
	ok = true
	return buf
}

fn calc_span_event_size(ev traces.SpanEventView) !u64 {
	ev_ns := timestamp_to_unix_nano(ev.timestamp)!
	if !observe.is_valid_utf8(ev.name) {
		return errors.new_literal(err_invalid_record, .invalid_input, 'invalid UTF-8 in span event name')
	}
	// Field 1: fixed64 time_unix_nano (proto3 omits scalar zero)
	mut total := if ev_ns != 0 { u64(9) } else { u64(0) }
	if ev.name.len > 0 {
		total = checked_add_u64(total, len_delimited_field_len(2, u64(ev.name.len))!)!
	}
	for i := 0; i < ev.attrs.len; i++ {
		kv_len := calc_key_value_size(ev.attrs[i])!
		total = checked_add_u64(total, len_delimited_field_len(3, kv_len)!)!
	}
	return total
}

fn calc_span_status_size(status traces.SpanStatus, desc string) !u64 {
	if !observe.is_valid_utf8(desc) {
		return errors.new_literal(err_invalid_record, .invalid_input, 'invalid UTF-8 in span status description')
	}
	mut total := u64(0)
	if desc != '' {
		total = checked_add_u64(total, len_delimited_field_len(2, u64(desc.len))!)!
	}
	code_val := span_status_to_otlp(status)
	if code_val != 0 {
		total = checked_add_u64(total, checked_add_u64(tag_wire_len(3), uvarint_wire_len(code_val))!)!
	}
	return total
}

// calc_span_wire_size validates span and returns its exact OTLP Protobuf Span message length.
fn calc_span_wire_size(span traces.SpanView) !u64 {
	if !span.trace_ctx.is_valid() {
		return errors.new_literal(err_invalid_record, .invalid_input, 'span has invalid trace context')
	}
	if span.has_parent && !span.parent_span_id.is_valid() {
		return errors.new_literal(err_invalid_record, .invalid_input, 'span has invalid parent_span_id')
	}
	if !observe.is_valid_utf8(span.scope_name) || !observe.is_valid_utf8(span.name) {
		return errors.new_literal(err_invalid_record, .invalid_input, 'invalid UTF-8 in span scope or name')
	}
	start_ns := timestamp_to_unix_nano(span.start_time)!
	end_ns := timestamp_to_unix_nano(span.end_time)!
	if end_ns < start_ns {
		return errors.new_literal(err_invalid_record, .invalid_input, 'span end_time precedes start_time')
	}

	// Field 1: trace_id (16 bytes -> 1 + 1 + 16 = 18B)
	// Field 2: span_id  (8 bytes  -> 1 + 1 + 8  = 10B)
	mut total := u64(28)
	// Field 4: parent_span_id (8 bytes -> 1 + 1 + 8 = 10B)
	if span.has_parent {
		total = checked_add_u64(total, 10)!
	}
	// Field 5: name
	if span.name.len > 0 {
		total = checked_add_u64(total, len_delimited_field_len(5, u64(span.name.len))!)!
	}
	// Field 6: kind
	kind_v := span_kind_to_otlp(span.kind)
	if kind_v != 0 {
		total = checked_add_u64(total, checked_add_u64(tag_wire_len(6), uvarint_wire_len(kind_v))!)!
	}
	// Field 7: fixed64 start_time_unix_nano (9B if non-zero)
	if start_ns != 0 {
		total = checked_add_u64(total, 9)!
	}
	// Field 8: fixed64 end_time_unix_nano (9B if non-zero)
	if end_ns != 0 {
		total = checked_add_u64(total, 9)!
	}
	// Field 9: repeated KeyValue attributes
	for i := 0; i < span.attrs.len; i++ {
		kv_len := calc_key_value_size(span.attrs[i])!
		total = checked_add_u64(total, len_delimited_field_len(9, kv_len)!)!
	}
	// Field 10: uint32 dropped_attributes_count
	if span.dropped_attrs > 0 {
		total = checked_add_u64(total, checked_add_u64(tag_wire_len(10), uvarint_wire_len(u64(span.dropped_attrs)))!)!
	}
	// Field 11: repeated Event events
	for i := 0; i < span.events.len; i++ {
		ev_len := calc_span_event_size(span.events[i])!
		total = checked_add_u64(total, len_delimited_field_len(11, ev_len)!)!
	}
	// Field 12: uint32 dropped_events_count
	if span.dropped_events > 0 {
		total = checked_add_u64(total, checked_add_u64(tag_wire_len(12), uvarint_wire_len(u64(span.dropped_events)))!)!
	}
	// Field 15: Status status
	status_len := calc_span_status_size(span.status, span.status_description)!
	if status_len > 0 {
		total = checked_add_u64(total, len_delimited_field_len(15, status_len)!)!
	}
	// Field 16: fixed32 flags (2B tag + 4B = 6B)
	if span.trace_ctx.flags().raw() != 0 {
		total = checked_add_u64(total, checked_add_u64(tag_wire_len(16), 4)!)!
	}
	return total
}

fn write_raw_fixed_16(mut w codec.Writer, field_num u32, raw [16]u8) ! {
	w.write_uvarint(proto_tag(field_num, 2))!
	w.write_uvarint(16)!
	for i := 0; i < 16; i++ {
		w.write_u8(raw[i])!
	}
}

fn write_raw_fixed_8(mut w codec.Writer, field_num u32, raw [8]u8) ! {
	w.write_uvarint(proto_tag(field_num, 2))!
	w.write_uvarint(8)!
	for i := 0; i < 8; i++ {
		w.write_u8(raw[i])!
	}
}

fn encode_span_into(span traces.SpanView, mut dst []u8) !int {
	mut w := codec.new_writer_into(mut dst, .little, make_codec_limits(u64(dst.len))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to initialize span writer')
	}
	tid := span.trace_ctx.trace_id().raw_bytes()
	sid := span.trace_ctx.span_id().raw_bytes()
	write_raw_fixed_16(mut w, 1, tid) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to write trace_id')
	}
	write_raw_fixed_8(mut w, 2, sid) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to write span_id')
	}
	if span.has_parent {
		psid := span.parent_span_id.raw_bytes()
		write_raw_fixed_8(mut w, 4, psid) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write parent_span_id')
		}
	}
	if span.name.len > 0 {
		write_string_field(mut w, 5, span.name) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write span name')
		}
	}
	kind_v := span_kind_to_otlp(span.kind)
	if kind_v != 0 {
		write_varint_field(mut w, 6, kind_v) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write span kind')
		}
	}
	start_ns := timestamp_to_unix_nano(span.start_time)!
	end_ns := timestamp_to_unix_nano(span.end_time)!
	if start_ns != 0 {
		write_fixed64_field(mut w, 7, start_ns) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write start_time_unix_nano')
		}
	}
	if end_ns != 0 {
		write_fixed64_field(mut w, 8, end_ns) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write end_time_unix_nano')
		}
	}
	for i := 0; i < span.attrs.len; i++ {
		write_key_value_field(mut w, 9, span.attrs[i]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write span attribute')
		}
	}
	if span.dropped_attrs > 0 {
		write_varint_field(mut w, 10, u64(span.dropped_attrs)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write dropped_attributes_count')
		}
	}
	for i := 0; i < span.events.len; i++ {
		ev := span.events[i]
		ev_len := calc_span_event_size(ev)!
		ev_ns := timestamp_to_unix_nano(ev.timestamp)!
		w.write_uvarint(proto_tag(11, 2)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write event tag')
		}
		w.write_uvarint(ev_len) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write event len')
		}
		if ev_ns != 0 {
			write_fixed64_field(mut w, 1, ev_ns) or {
				errors.destroy_error(err)
				return errors.new_literal(err_encode_failed, .internal, 'failed to write event time')
			}
		}
		if ev.name.len > 0 {
			write_string_field(mut w, 2, ev.name) or {
				errors.destroy_error(err)
				return errors.new_literal(err_encode_failed, .internal, 'failed to write event name')
			}
		}
		for j := 0; j < ev.attrs.len; j++ {
			write_key_value_field(mut w, 3, ev.attrs[j]) or {
				errors.destroy_error(err)
				return errors.new_literal(err_encode_failed, .internal, 'failed to write event attribute')
			}
		}
	}
	if span.dropped_events > 0 {
		write_varint_field(mut w, 12, u64(span.dropped_events)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write dropped_events_count')
		}
	}
	status_len := calc_span_status_size(span.status, span.status_description)!
	if status_len > 0 {
		w.write_uvarint(proto_tag(15, 2)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write status tag')
		}
		w.write_uvarint(status_len) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write status len')
		}
		if span.status_description.len > 0 {
			write_string_field(mut w, 2, span.status_description) or {
				errors.destroy_error(err)
				return errors.new_literal(err_encode_failed, .internal, 'failed to write status message')
			}
		}
		code_val := span_status_to_otlp(span.status)
		if code_val != 0 {
			write_varint_field(mut w, 3, code_val) or {
				errors.destroy_error(err)
				return errors.new_literal(err_encode_failed, .internal, 'failed to write status code')
			}
		}
	}
	flags_raw := span.trace_ctx.flags().raw()
	if flags_raw != 0 {
		write_fixed32_field(mut w, 16, u32(flags_raw)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write span flags')
		}
	}
	if w.written_len() != dst.len {
		return errors.new_literal(err_encode_failed, .internal, 'encoded span byte length mismatch')
	}
	return w.written_len()
}

// calc_log_wire_size validates rec and returns its exact OTLP Protobuf LogRecord message length.
fn calc_log_wire_size(rec logs.LogRecordView) !u64 {
	if rec.level == .unset {
		return errors.new_literal(err_invalid_record, .invalid_input, 'log record has unset level')
	}
	time_ns := timestamp_to_unix_nano(rec.timestamp)!
	if rec.has_trace && !rec.trace_ctx.is_valid() {
		return errors.new_literal(err_invalid_record, .invalid_input, 'log record has invalid trace context')
	}
	if !observe.is_valid_utf8(rec.target) || !observe.is_valid_utf8(rec.message) {
		return errors.new_literal(err_invalid_record, .invalid_input, 'invalid UTF-8 in log target or message')
	}
	// Field 1: fixed64 time_unix_nano (proto3 omits scalar zero)
	mut total := if time_ns != 0 { u64(9) } else { u64(0) }
	// Field 2: SeverityNumber severity_number
	sev := log_level_to_otlp_severity(rec.level)
	total = checked_add_u64(total, checked_add_u64(tag_wire_len(2), uvarint_wire_len(sev))!)!
	// Field 3: string severity_text
	sev_txt := logs.level_name(rec.level)
	total = checked_add_u64(total, len_delimited_field_len(3, u64(sev_txt.len))!)!
	// Field 5: AnyValue body { string_value = rec.message }
	body_any_len := len_delimited_field_len(1, u64(rec.message.len))!
	total = checked_add_u64(total, len_delimited_field_len(5, body_any_len)!)!
	// Field 6: repeated KeyValue attributes
	for i := 0; i < rec.attrs.len; i++ {
		kv_len := calc_key_value_size(rec.attrs[i])!
		total = checked_add_u64(total, len_delimited_field_len(6, kv_len)!)!
	}
	// Fields 8, 9, 10: flags, trace_id (16B), span_id (8B) when correlated with trace
	if rec.has_trace {
		if rec.trace_ctx.flags().raw() != 0 {
			total = checked_add_u64(total, 5)! // 1B tag + 4B fixed32
		}
		total = checked_add_u64(total, 18)! // field 9: 1B tag + 1B len + 16B
		total = checked_add_u64(total, 10)! // field 10: 1B tag + 1B len + 8B
	}
	return total
}

fn encode_log_into(rec logs.LogRecordView, mut dst []u8) !int {
	mut w := codec.new_writer_into(mut dst, .little, make_codec_limits(u64(dst.len))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to initialize log writer')
	}
	time_ns := timestamp_to_unix_nano(rec.timestamp)!
	if time_ns != 0 {
		write_fixed64_field(mut w, 1, time_ns) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write log time_unix_nano')
		}
	}
	write_varint_field(mut w, 2, log_level_to_otlp_severity(rec.level)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to write severity_number')
	}
	write_string_field(mut w, 3, logs.level_name(rec.level)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to write severity_text')
	}
	body_any_len := len_delimited_field_len(1, u64(rec.message.len))!
	w.write_uvarint(proto_tag(5, 2)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to write body tag')
	}
	w.write_uvarint(body_any_len) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to write body len')
	}
	write_string_field(mut w, 1, rec.message) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to write body string_value')
	}
	for i := 0; i < rec.attrs.len; i++ {
		write_key_value_field(mut w, 6, rec.attrs[i]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write log attribute')
		}
	}
	if rec.has_trace {
		flags_raw := rec.trace_ctx.flags().raw()
		if flags_raw != 0 {
			write_fixed32_field(mut w, 8, u32(flags_raw)) or {
				errors.destroy_error(err)
				return errors.new_literal(err_encode_failed, .internal, 'failed to write log trace flags')
			}
		}
		tid := rec.trace_ctx.trace_id().raw_bytes()
		sid := rec.trace_ctx.span_id().raw_bytes()
		write_raw_fixed_16(mut w, 9, tid) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write log trace_id')
		}
		write_raw_fixed_8(mut w, 10, sid) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write log span_id')
		}
	}
	if w.written_len() != dst.len {
		return errors.new_literal(err_encode_failed, .internal, 'encoded log byte length mismatch')
	}
	return w.written_len()
}

fn calc_scope_inner_size(scope_name string, scope_version string) !u64 {
	mut total := u64(0)
	if scope_name != '' {
		total = checked_add_u64(total, len_delimited_field_len(1, u64(scope_name.len))!)!
	}
	if scope_version != '' {
		total = checked_add_u64(total, len_delimited_field_len(2, u64(scope_version.len))!)!
	}
	return total
}

// calc_batch_request_size computes the exact byte length of ExportTraceServiceRequest
// or ExportLogsServiceRequest (both share identical nested field numbers 1 -> {1, 2 -> {1, 2*}}).
fn calc_batch_request_size(resource_wire_len u64, scope_name string, scope_version string, records_field_sum u64) !u64 {
	scope_inner := calc_scope_inner_size(scope_name, scope_version)!
	mut scope_container_inner := records_field_sum
	if scope_inner > 0 {
		scope_container_inner = checked_add_u64(len_delimited_field_len(1, scope_inner)!,
			scope_container_inner)!
	}
	mut resource_container_inner := len_delimited_field_len(2, scope_container_inner)!
	if resource_wire_len > 0 {
		resource_container_inner = checked_add_u64(len_delimited_field_len(1, resource_wire_len)!,
			resource_container_inner)!
	}
	return len_delimited_field_len(1, resource_container_inner)
}

fn encode_batch_request(resource_wire []u8, scope_name string, scope_version string, records []QueuedRecord) ![]u8 {
	mut records_field_sum := u64(0)
	for i := 0; i < records.len; i++ {
		flen := len_delimited_field_len(2, u64(records[i].payload.len))!
		records_field_sum = checked_add_u64(records_field_sum, flen)!
	}
	scope_inner := calc_scope_inner_size(scope_name, scope_version)!
	mut scope_container_inner := records_field_sum
	if scope_inner > 0 {
		scope_container_inner = checked_add_u64(len_delimited_field_len(1, scope_inner)!,
			scope_container_inner)!
	}
	mut resource_container_inner := len_delimited_field_len(2, scope_container_inner)!
	if resource_wire.len > 0 {
		resource_container_inner = checked_add_u64(len_delimited_field_len(1, u64(resource_wire.len))!,
			resource_container_inner)!
	}
	total_len := len_delimited_field_len(1, resource_container_inner)!
	if total_len > max_safe_buffer_bytes {
		return errors.new_literal(err_encode_failed, .limit_exceeded, 'batch wire payload exceeds buffer cap')
	}
	mut buf := []u8{len: int(total_len)}
	mut ok := false
	defer {
		if !ok {
			unsafe { buf.free() }
		}
	}
	mut w := codec.new_writer_into(mut buf, .little, make_codec_limits(total_len)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to initialize batch writer')
	}
	// Field 1: ResourceSpans / ResourceLogs
	w.write_uvarint(proto_tag(1, 2)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to write resource container tag')
	}
	w.write_uvarint(resource_container_inner) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to write resource container len')
	}
	if resource_wire.len > 0 {
		write_bytes_field(mut w, 1, resource_wire) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write resource wire bytes')
		}
	}
	// Field 2: ScopeSpans / ScopeLogs
	w.write_uvarint(proto_tag(2, 2)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to write scope container tag')
	}
	w.write_uvarint(scope_container_inner) or {
		errors.destroy_error(err)
		return errors.new_literal(err_encode_failed, .internal, 'failed to write scope container len')
	}
	if scope_inner > 0 {
		w.write_uvarint(proto_tag(1, 2)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write scope tag')
		}
		w.write_uvarint(scope_inner) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write scope len')
		}
		if scope_name != '' {
			write_string_field(mut w, 1, scope_name) or {
				errors.destroy_error(err)
				return errors.new_literal(err_encode_failed, .internal, 'failed to write scope name')
			}
		}
		if scope_version != '' {
			write_string_field(mut w, 2, scope_version) or {
				errors.destroy_error(err)
				return errors.new_literal(err_encode_failed, .internal, 'failed to write scope version')
			}
		}
	}
	// Field 2 (repeated): Span / LogRecord
	for i := 0; i < records.len; i++ {
		write_bytes_field(mut w, 2, records[i].payload) or {
			errors.destroy_error(err)
			return errors.new_literal(err_encode_failed, .internal, 'failed to write record payload')
		}
	}
	if w.written_len() != int(total_len) {
		return errors.new_literal(err_encode_failed, .internal, 'batch wire length mismatch')
	}
	ok = true
	return buf
}

fn skip_proto_field_slice(buf []u8, pos int, wire_type u64) !int {
	match wire_type {
		0 {
			_, n := codec.decode_uvarint(buf[pos..]) or {
				errors.destroy_error(err)
				return errors.new_literal(err_corrupt_reply, .corrupt, 'corrupt varint in OTLP reply')
			}
			return pos + n
		}
		1 {
			if buf.len - pos < 8 {
				return errors.new_literal(err_corrupt_reply, .corrupt, 'truncated 64-bit field in OTLP reply')
			}
			return pos + 8
		}
		2 {
			flen, n := codec.decode_uvarint(buf[pos..]) or {
				errors.destroy_error(err)
				return errors.new_literal(err_corrupt_reply, .corrupt, 'corrupt length-delimited field in OTLP reply')
			}
			after := pos + n
			if flen > u64(buf.len - after) || flen > u64(max_int) {
				return errors.new_literal(err_corrupt_reply, .corrupt, 'truncated length-delimited field in OTLP reply')
			}
			return after + int(flen)
		}
		5 {
			if buf.len - pos < 4 {
				return errors.new_literal(err_corrupt_reply, .corrupt, 'truncated 32-bit field in OTLP reply')
			}
			return pos + 4
		}
		else {
			return errors.new_literal(err_corrupt_reply, .corrupt, 'unsupported protobuf wire type in OTLP reply')
		}
	}
}

fn decode_partial_success_msg_into(sub []u8, want_msg bool, mut acc PartialSuccess) ! {
	mut pos := 0
	for pos < sub.len {
		tag, tn := codec.decode_uvarint(sub[pos..]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_corrupt_reply, .corrupt, 'corrupt tag in partial_success')
		}
		pos += tn
		field_num := tag >> 3
		wire_type := tag & 0x07
		if field_num == 0 || tag > u64(max_u32) {
			return errors.new_literal(err_corrupt_reply, .corrupt, 'invalid field tag in partial_success')
		}
		if field_num == 1 {
			if wire_type != 0 {
				return errors.new_literal(err_corrupt_reply, .corrupt, 'invalid wire type for rejected count')
			}
			raw_v, vn := codec.decode_uvarint(sub[pos..]) or {
				errors.destroy_error(err)
				return errors.new_literal(err_corrupt_reply, .corrupt, 'corrupt rejected varint')
			}
			pos += vn
			v := i64(raw_v)
			if v < 0 {
				return errors.new_literal(err_corrupt_reply, .corrupt, 'negative rejected count in partial_success')
			}
			// Explicit wire presence always overwrites previous value (including explicit 0).
			acc.rejected = v
		} else if field_num == 2 {
			if wire_type != 2 {
				return errors.new_literal(err_corrupt_reply, .corrupt, 'invalid wire type for error_message')
			}
			msg_len_u64, ln := codec.decode_uvarint(sub[pos..]) or {
				errors.destroy_error(err)
				return errors.new_literal(err_corrupt_reply, .corrupt, 'corrupt error_message length')
			}
			pos += ln
			if msg_len_u64 > u64(sub.len - pos) || msg_len_u64 > u64(max_int) {
				return errors.new_literal(err_corrupt_reply, .corrupt, 'error_message length exceeds reply bounds')
			}
			mlen := int(msg_len_u64)
			if mlen > 0 {
				msg_view := unsafe { tos(&sub[pos], mlen) }
				if !observe.is_valid_utf8(msg_view) {
					return errors.new_literal(err_corrupt_reply, .corrupt, 'invalid UTF-8 in partial_success error_message')
				}
				if want_msg {
					if acc.error_message != '' {
						unsafe { acc.error_message.free() }
						acc.error_message = ''
					}
					acc.error_message = msg_view.clone()
				}
			} else if want_msg && acc.error_message != '' {
				// Explicit empty string overwrites earlier value per Protobuf merge semantics.
				unsafe { acc.error_message.free() }
				acc.error_message = ''
			}
			pos += mlen
		} else {
			pos = skip_proto_field_slice(sub, pos, wire_type)!
		}
	}
}

fn decode_export_response_internal(body []u8, want_msg bool) !PartialSuccess {
	if body.len == 0 {
		return PartialSuccess{}
	}
	mut pos := 0
	mut result := PartialSuccess{}
	mut ok := false
	defer {
		if !ok {
			result.destroy()
		}
	}
	for pos < body.len {
		tag, tn := codec.decode_uvarint(body[pos..]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_corrupt_reply, .corrupt, 'corrupt tag in OTLP response')
		}
		pos += tn
		field_num := tag >> 3
		wire_type := tag & 0x07
		if field_num == 0 || tag > u64(max_u32) {
			return errors.new_literal(err_corrupt_reply, .corrupt, 'invalid field tag in OTLP response')
		}
		if field_num == 1 {
			if wire_type != 2 {
				return errors.new_literal(err_corrupt_reply, .corrupt, 'invalid wire type for partial_success')
			}
			sub_len_u64, ln := codec.decode_uvarint(body[pos..]) or {
				errors.destroy_error(err)
				return errors.new_literal(err_corrupt_reply, .corrupt, 'truncated partial_success length')
			}
			pos += ln
			if sub_len_u64 > u64(body.len - pos) || sub_len_u64 > u64(max_int) {
				return errors.new_literal(err_corrupt_reply, .corrupt, 'truncated partial_success message')
			}
			slen := int(sub_len_u64)
			sub := unsafe { body[pos..pos + slen] }
			pos += slen
			// Protobuf merge semantics for repeated singular submessages: decode directly into acc.
			decode_partial_success_msg_into(sub, want_msg, mut result)!
		} else {
			pos = skip_proto_field_slice(body, pos, wire_type)!
		}
	}
	ok = true
	return result
}

// decode_export_response parses an uncompressed OTLP ExportTraceServiceResponse
// or ExportLogsServiceResponse Protobuf payload. Caller must call destroy() on
// the returned PartialSuccess under -gc none.
pub fn decode_export_response(body []u8) !PartialSuccess {
	return decode_export_response_internal(body, true)
}

fn has_http_header_control_bytes(s string) bool {
	for i := 0; i < s.len; i++ {
		b := s[i]
		if (b < 0x20 && b != `\t`) || b == 0x7f {
			return true
		}
	}
	return false
}

fn ascii_eq_ci_trimmed_range(s string, start int, end int, target string) bool {
	mut lo := start
	mut hi := end
	for lo < hi && (s[lo] == ` ` || s[lo] == `\t`) {
		lo++
	}
	for hi > lo && (s[hi - 1] == ` ` || s[hi - 1] == `\t`) {
		hi--
	}
	if hi - lo != target.len {
		return false
	}
	for i := 0; i < target.len; i++ {
		mut a := s[lo + i]
		mut b := target[i]
		if a >= `A` && a <= `Z` {
			a += 32
		}
		if b >= `A` && b <= `Z` {
			b += 32
		}
		if a != b {
			return false
		}
	}
	return true
}

fn ascii_eq_ci_trimmed(s string, target string) bool {
	return ascii_eq_ci_trimmed_range(s, 0, s.len, target)
}

fn is_valid_protobuf_content_type(ct string) bool {
	if ct == '' {
		return true
	}
	if has_http_header_control_bytes(ct) || !observe.is_valid_utf8(ct) {
		return false
	}
	mut semi := ct.len
	for i := 0; i < ct.len; i++ {
		if ct[i] == `;` {
			semi = i
			break
		}
	}
	return ascii_eq_ci_trimmed_range(ct, 0, semi, protobuf_content_type)
}

fn is_blank_ascii(s string) bool {
	for i := 0; i < s.len; i++ {
		if s[i] != ` ` && s[i] != `\t` {
			return false
		}
	}
	return true
}

// decode_reply_rejected_count enforces compressed raw byte limits, bounded gzip
// decompression (anti-bomb via codec.compress), and OTLP partial_success decoding.
fn decode_reply_rejected_count(raw []u8, content_encoding string, max_raw_bytes u64, max_reply_bytes u64, max_ratio u32) !i64 {
	if u64(raw.len) > max_raw_bytes {
		return errors.new_literal(err_reply_too_large, .limit_exceeded, 'raw HTTP reply exceeds max_reply_raw_bytes')
	}
	if is_blank_ascii(content_encoding) || ascii_eq_ci_trimmed(content_encoding, 'identity') {
		if u64(raw.len) > max_reply_bytes {
			return errors.new_literal(err_reply_too_large, .limit_exceeded, 'uncompressed HTTP reply exceeds max_reply_bytes')
		}
		ps := decode_export_response_internal(raw, false)!
		return ps.rejected
	}
	if ascii_eq_ci_trimmed(content_encoding, 'gzip') {
		if raw.len == 0 {
			return errors.new_literal(err_corrupt_reply, .corrupt, 'empty gzip HTTP reply')
		}
		min_ratio_bytes := if max_reply_bytes < 1024 { max_reply_bytes } else { u64(1024) }
		mem_cap := if max_reply_bytes > max_u64 / 2 { max_u64 } else { max_reply_bytes * 2 }
		comp_limits := compress.Limits{
			max_input_bytes:       max_raw_bytes
			max_output_bytes:      max_reply_bytes
			max_expansion_ratio:   max_ratio
			min_ratio_check_bytes: min_ratio_bytes
			max_memory_bytes:      mem_cap
			max_dictionary_bytes:  1
		}
		mut dec := compress.decode(raw, .gzip, comp_limits) or {
			code := errors.code_of(err)
			errors.destroy_error(err)
			if code == compress.err_input_too_large || code == compress.err_output_too_large
				|| code == compress.err_ratio_exceeded || code == compress.err_memory_limit_exceeded {
				return errors.new_literal(err_reply_too_large, .limit_exceeded, 'decompressed HTTP reply exceeds anti-bomb limits')
			}
			return errors.new_literal(err_corrupt_reply, .corrupt, 'corrupt gzip HTTP reply')
		}
		defer {
			dec.destroy()
		}
		ps := decode_export_response_internal(dec.bytes(), false)!
		return ps.rejected
	}
	return errors.new_literal(err_unsupported_encoding, .unsupported, 'unsupported HTTP Content-Encoding in OTLP reply')
}
